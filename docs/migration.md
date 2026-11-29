# Migrate an application vhost with Terraform

Run blue (the existing cluster) and green (the new EC2 cluster) side by side. Build green using the cluster module in **module/**. The [cluster example](../examples/cluster/main.tf) shows the caller configuration. For the cutover, the [migration example](../examples/migration/main.tf) calls the optional [migration module](../migration/main.tf) from a separate root with its own state. The migration module imports reviewed topology and can move a frozen backlog through a bounded RabbitMQ Shovel. Operators choose the maintenance window and switch application connections. Rehearse with the actual source version, policies, clients and representative messages before production. [RabbitMQ blue-green migration](https://www.rabbitmq.com/docs/blue-green-upgrade)

## 1. Connect and inventory

- Choose a distinct cluster name, VPC CIDR and Terraform state for green. Give the runner access to both management APIs. Every green broker must resolve and reach blue's AMQP listener, since a Shovel can run on any green broker. For TLS, use hostnames covered by the certificates and trust the respective CAs. Use credentials unique to blue for the source connection.
- For two VPCs in the same AWS account and region, set **source_network** on green. Terraform creates the peering connection, green private routes, AMQP listener egress and an association of green's private DNS zone with blue's VPC. Use the **network** output to add a return route from blue's broker subnets to green's CIDR via that peering ID. Allow blue AMQP listener ingress from green's private subnet CIDRs. If blue uses a private hosted zone, associate it with green's VPC or provide a Route 53 Resolver forwarding path. Avoid overlapping CIDRs or DNS zones. For an existing private route, VPN, Transit Gateway, or reachable public source, set **source_amqps_cidrs** to blue's endpoint addresses and **source_amqps_port** to its listener port (5671 for TLS or 5672 for plaintext). For a public source allow green's NAT egress addresses on blue. The control-plane runner needs its own HTTPS routes and permissions.
- Set the cluster module input **migration_source_ca_pem** to the contents of blue's public CA bundle before applying green if blue uses a private CA. Green installs it solely for outbound Shovel connections. An empty setting uses the broker container's system CA store. To change it on an existing green deployment, roll the new user data onto every broker as described in [operations](operations.md).
- Inventory vhosts, clients and their declarations, queue types and replication, policies/operator policies, limits, DLXs, TTLs, priorities, temporary queues, streams, plugins, existing shovels/federation and unacknowledged messages. Save an encrypted definitions export and a tested recovery point. Determine whether applications depend on the original delivery exchange/routing key, expiration time, user ID validation or strict ordering.
- Create the application vhost and application users/permissions on green. Create temporary migration identities. Blue's API identity needs management read visibility for the vhost, queue stats and cluster nodes. Green's API identity needs permission to import vhost definitions, inspect nodes/queues and manage Shovel parameters. Scope the AMQP source login to reading the selected queues and the destination login to publishing through the default exchange in the target vhost. Use distinct credentials and test their passive queue access on the installed versions. Restrict who can read runtime parameters, definitions and backups during migration. The active Shovel parameter contains connection credentials.

## 2. Prepare and apply topology

Run the commands in this guide from the repository checkout. Copy the profile below. Set **tls_enabled** independently on the **blue** and **green** profile entries to match each cluster. Omitted flags default to true. For TLS, use an HTTPS management URL and an absolute CA file path (or system roots). For plaintext, set **tls_enabled** to false and use an HTTP management URL. Set **management** to each cluster's **ui_url**, including its port. For a runner reaching the cluster over the internet, use **public_endpoints.ui_url** and allow the runner's egress IP in **public_access.management_cidrs**. For a Shovel reaching blue over the internet, use the hostname and port from blue's **public_endpoints.amqp_endpoint** and allow green's NAT egress IPs in blue's **public_access.amqp_cidrs**. For a source using **use_prefixed_ports**, set **blue.amqp_port** in the profile and **source_amqps_port** in green's cluster module to 15671 (TLS) or 15672 (plaintext), including for peered VPCs. The Shovel connects to green on localhost, so omit **green.amqp_port** for a module-managed destination. This selects its native broker port, 5671 or 5672. For a standard source the same native ports are the defaults. Update or remove explicit **amqp_port** values when changing modes. Plaintext transfers expose credentials and payloads on that network segment. The Python helper prompts for passwords or reads **BLUE_API_PASSWORD** and **GREEN_API_PASSWORD** from the environment. Supply them from your secret store in Terraform automation. The transfer stage also reads **BLUE_SHOVEL_PASSWORD** and **GREEN_SHOVEL_PASSWORD**.

~~~bash
cp docs/migration.example.json migration.json
python3 migration/migrate.py --config migration.json prepare --classic-to-quorum orders.migration-plan.json
~~~

Review the generated JSON alongside the source export. With **--classic-to-quorum**, eligible durable classic queues become quorum queues, obsolete mirroring and queue-mode settings are removed, and policies left empty by that removal are dropped. Without the flag, compatible types are preserved. The plan includes queues, exchanges, bindings and policies. Create users, permissions, vhost limits, operator policies and approved external integrations separately. Temporary queues and streams require their own application-specific plan. Test redeclarations and priorities against the target version. The queue type is immutable after declaration. [RabbitMQ definitions](https://www.rabbitmq.com/docs/definitions)

Use one migration state per vhost/cutover. For a cutover already tracked by the previous standalone migration root, reuse its existing state key and workspace. The example includes state moves for its earlier resource addresses. Copy **examples/cluster/backend.tf.example** to **examples/migration/backend.tf**, and set a unique key such as **rabbitmq/cutovers/orders.tfstate** in the versioned state bucket. Copy **examples/migration/terraform.tfvars.example** to **examples/migration/terraform.tfvars**. Set the profile and plan paths and leave **queue_baselines** empty initially. Import checks for conflicting target objects, verifies what the API actually imported and can resume a matching partial import. Terraform plans describe the operation and the reviewed JSON contains the actual RabbitMQ declarations.

~~~bash
terraform -chdir=examples/migration init
terraform -chdir=examples/migration plan -out=schema.tfplan
terraform -chdir=examples/migration apply schema.tfplan
~~~

Run the cluster smoke test. Confirm all expected replicas are online and rehearse a publish/consume through the real application identity and endpoint. Freeze application topology changes before final cutover.

## 3. Move messages

Choose one path per queue:

1. **Drain using the existing consumers.** Pause blue publishers and wait for outstanding publisher confirms. Keep blue consumers running until ready and unacknowledged counts are both zero. Stop the consumers. This preserves the original delivery and expiration semantics and works when the source needs client-certificate authentication. For streams, plan offset translation and replay independently.
2. **Carry a queued backlog to green.** Pause blue publishers, wait for confirms, stop blue consumers cleanly, and keep green publishers and consumers stopped. Include scheduled publishers, shovel/federation links, retry queues and DLX paths in the freeze. Wait for zero consumers, zero unacknowledged deliveries and stable ready counts across at least two management refreshes. Record a baseline for each queue and verify its target is empty. Keep these counts in the cutover record for retries.

For the second path enter the original counts in **examples/migration/terraform.tfvars**. The example below is illustrative; use the actual queue names and counts from the freeze.

~~~hcl
queue_baselines = {
  "orders"       = 1200
  "orders.retry" = 0
}
transfer_timeout_seconds = 3600
~~~

~~~bash
terraform -chdir=examples/migration plan -out=backlog.tfplan
terraform -chdir=examples/migration apply -parallelism=1 backlog.tfplan
~~~

For each queue Terraform starts or follows a bounded AMQP 0-9-1 Shovel on green. It uses the configured transport independently on each connection, verifying the peer and hostname for TLS. It uses predeclared queues, persistent destination messages and source acknowledgements after destination confirms. It checks that the destination has at least three online replicas and all members are online before moving a backlog. A completed Shovel removes its runtime parameter. The provisioner waits for zero ready on blue, zero unacknowledged and zero consumers on both sides, and the original total on green. The helper blocks expiry/length-limited queues during transfer. Review per-message TTL, application headers, validated user IDs, deduplication and delivery order separately. Transfers target the queue directly and can change the delivery envelope. Use the consumer-drain path for workloads that rely on those semantics. [RabbitMQ dynamic Shovel](https://www.rabbitmq.com/docs/shovel-dynamic)

## 4. Verify, switch and recover

- While clients are still paused, verify every queue against the original baseline. For a read-only check run **python3 migration/migrate.py --config migration.json verify orders --expected 1200**, substituting the recorded count. Also check DLQs, message IDs where available, queue replica state and a representative application round trip in a separate queue.
- Switch application connection settings and trusted CA to green. Start consumers, then publishers. Check publisher confirms, redeliveries, application errors, processing lag and old-cluster connections. Keep blue intact through the agreed rollback window. Revoke the temporary users and remove obsolete routes/trust after acceptance.
- A network failure between destination confirmation and source acknowledgement can produce duplicates. Consumers should deduplicate by application message ID. A count mismatch, even with an empty source, requires reconciliation. Repeated message expiry, redelivery limits or dropped publishes can also affect totals. Keep both sides frozen while investigating.
- A failed or timed-out apply may leave a Shovel running. Inspect **Admin → Shovel Status** on green, both queue counts, TLS trust and network/auth errors. Repair the cause, wait for stats to settle, then re-plan and apply using the original counts. The runner follows an existing transfer and handles partial progress whose total still reconciles. A completed Terraform resource records the operation in state. Use the read-only check to observe later live counts. Protect state separately from the credentials.
- Before any messages have moved or been accepted by green, rollback is a client switch back to blue. After a transfer or new green writes, pause both sides, stop any active transfer, reconcile ready/unacknowledged messages and application processing, then drain green or run a separately rehearsed reverse transfer for the outstanding data. Resume blue only once it has the required backlog and any duplicated business operations are accounted for. Destroying the migration state or switching DNS alone cannot reverse a transfer.
