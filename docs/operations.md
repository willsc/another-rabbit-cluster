# Operating the cluster

## Acceptance in the target AWS account

Check the Terraform plan against the intended account and AZs, network ranges, image digest, disk capacity, backup retention and alarm recipients. After apply, use the SSM test host and the **rmq-smoke** command in the [deployment guide](../README.md). Repeat a persistent publish/consume from the real client network and application vhost, with hostname verification enabled for TLS. Run peak-rate and backlog replay tests while recording p99 confirm latency, queue depth, EBS latency and recovery time. Choose instance and volume sizing from those measurements.

Rehearse loss of one broker and, for multi-AZ, isolation of the brokers in one AZ in staging. Check confirmed messages, replica recovery and application reconnection. Enforce heartbeats and bounded retries in clients. Internal NLBs check local RabbitMQ readiness, resource alarms and a majority of expected broker identities. AWS can fail open when every target is unhealthy. [AWS NLB health checks](https://docs.aws.amazon.com/elasticloadbalancing/latest/network/target-group-health-checks.html)

## Monitoring and diagnosis

Broker logs stream to **/rabbitmq/<cluster>** in CloudWatch Logs with 30-day retention. CloudWatch alarms cover unhealthy NLB targets, data disks with 10 GB or less free and, in TLS mode, leaf certificates within 30 days of expiry. With a `self_signed` or `imported` public certificate, a further alarm watches the ACM **DaysToExpiry** metric for it. Missing metric samples trigger an alarm. Connect a monitored SNS topic and exercise its delivery. RabbitMQ applies flow control at its 5 GB disk-free limit or 55% RAM watermark. The **RabbitMQ cluster** Grafana dashboard displays reachability, ready and unacknowledged messages, client connections and free disk. Prometheus evaluates **RabbitMQBrokerUnreachable** and **RabbitMQScrapeMajorityLost** and shows them on its Alerts page. CloudWatch alarms provide the SNS notification path.

The monitoring host scrapes each broker's DNS name on 15691 (HTTPS with the cluster CA) or 15692 (HTTP). Its security group is the only permitted scrape source. Open the monitoring UIs using the SSM commands in the example's **monitoring** output. Prometheus and Grafana bind to host loopback. Their data lives on a separate 40 GiB encrypted gp3 volume included in daily DLM snapshots. Prometheus retains up to 15 days of samples with a 20 GiB block limit. A monitoring host replacement reattaches that volume. The Grafana secret supplies the initial administrator password on a fresh database. Coordinate subsequent changes in Grafana and Secrets Manager.

For internal-only deployments, `terraform output -json monitoring` lists the Prometheus and Grafana tunnels and the private `broker_metrics` URLs. Access those broker URLs from the monitoring host over SSM. In TLS mode use `/opt/rmq/monitoring/config/prometheus/ca.pem` there to verify the broker hostname.

For internet-facing deployments, use the URLs in `terraform output -json public_endpoints` from an allowlisted network. Check an AMQP publish/consume, sign in to management and Grafana, and query Prometheus and each broker metrics URL using the Prometheus credentials in Secrets Manager. The NLB forwards monitoring traffic to NGINX on the host’s private IP. The proxy authenticates metrics requests and forwards each broker path to that broker’s metrics plugin. The native UIs still bind to loopback for SSM. The public Prometheus readiness path `/-/ready` is available without credentials to allowed clients and the NLB health checks.

If public monitoring fails while private monitoring works, inspect `sudo journalctl -u nginx -u rmq-bootstrap`, NLB target health, the public hostname, certificate and monitoring CIDRs. To rotate the public Prometheus password, update its Secrets Manager value (keep username `prometheus`) and run `sudo /opt/rmq/monitoring/public-bootstrap.sh` on the monitoring host. Recheck authenticated access after rotation.

On an existing deployment adopting monitoring, apply the module update, then roll each broker using the procedure below to enable its metrics plugin. Prometheus reports each target as up after that broker's first successful scrape. Use these commands on the monitoring host over SSM to inspect bootstrap, storage and container status.

~~~bash
sudo journalctl -u rmq-bootstrap --since today
findmnt /srv/rmq-monitoring
sudo docker compose -p rmq-monitoring -f /opt/rmq/monitoring/compose.yaml --env-file /opt/rmq/monitoring/.env ps
~~~

On a broker via SSM, use the following checks. A new follower waits for the seed broker on fresh storage. Existing members retain their node names and cluster metadata on EBS.

~~~bash
sudo journalctl -u rmq-bootstrap -u rmq -u rmq-ready -u rmq-metrics --since today
findmnt /srv/rabbitmq
sudo docker exec rabbitmq rabbitmq-diagnostics cluster_status
sudo docker exec rabbitmq rabbitmq-diagnostics listeners
sudo docker exec rabbitmq rabbitmq-diagnostics check_local_alarms
~~~

## Changing the transport on a running cluster

**tls_enabled** changes the client, management and Erlang distribution protocols together. Brokers using different distribution protocols cannot form one cluster. Use a coordinated outage for an in-place change. For a side-by-side change, deploy green with the desired transport and use the [migration workflow](migration.md). [RabbitMQ inter-node TLS](https://www.rabbitmq.com/docs/clustering-ssl)

1. Back up the cluster and record queue counts. Set the new flag and inspect a saved Terraform plan. Expect replacement of the EC2 hosts, their attachments and the two listener target groups. Verify each broker retains its data volume, node identity and AZ. Include the smoke-test host in the change.
2. Before enabling TLS, distribute the cluster CA to clients and verify the broker certificates are current. The cluster retains its Secrets Manager signing material and identities in both modes. Renew any expired leaves before replacing the hosts.
3. Pause publishers and wait for confirms. Stop consumers cleanly, settle unacknowledged deliveries, and stop the broker service on every node with **sudo systemctl stop rmq**. Apply the reviewed plan during the outage. The replacement brokers mount their previous volumes using the new configuration.
4. Wait for all replicas and load balancer targets. Run **rmq-smoke** from the new test host, update clients to the new endpoint scheme and port, and verify a publish/consume round trip before resuming traffic. Reverting the flag requires the same coordinated procedure.

## Rolling maintenance and TLS

Take a recovery point, confirm all brokers and relevant quorum queues are online, and change one broker at a time. On the selected broker run:

~~~bash
sudo docker exec rabbitmq rabbitmq-upgrade await_online_quorum_plus_one
sudo docker exec rabbitmq rabbitmq-upgrade drain
~~~

Wait for clients to reconnect and the target to leave service. Run Terraform in the caller root. The example uses the module label **rabbitmq**. For an AMI, image or bootstrap update, deliberately replace one instance, for example:

~~~bash
terraform plan -replace='module.rabbitmq.aws_instance.host["rmq-2"]' -out=roll.tfplan
terraform show roll.tfplan
terraform apply roll.tfplan
~~~

Confirm the plan retains the existing data disk and IP and affects only the intended host. The bootstrap verifies the EBS volume ID and filesystem, grows ext4, checks the stored cookie, and reuses the existing data. If needed, run **rabbitmq-upgrade revive** inside the restarted broker. Verify readiness, queue replica synchronization and a smoke test before the next node. Terraform ignores routine AMI/user-data changes on running instances so new packages, cluster size, source CA or templates reach existing hosts during a controlled roll. Review RabbitMQ's supported upgrade sequence and feature flags before each version change. [RabbitMQ rolling upgrades](https://www.rabbitmq.com/docs/upgrade)

In TLS mode, each broker uses a leaf certificate valid for one year. To renew, run **python3 ../../module/scripts/renew-leaf.py rmq-2** from **examples/cluster** with access to the authority and that node's secret. From another caller root, use the path to the same script in your module checkout and expose its **brokers** and **signing_secret_arn** outputs as shown in the [example](../examples/cluster/outputs.tf). Drain the broker, restart **rmq-bootstrap.service** to retrieve the new material, restart **rmq.service**, revive if needed and verify the presented certificate and smoke test. Repeat one node at a time. Distribute replacement CA trust to applications before a CA rollover.

The public endpoint certificate depends on `public_access.certificate_source`. ACM renews an `acm` certificate while its DNS validation record remains. A `self_signed` certificate is valid for one year. To renew it, run **python3 ../../module/scripts/renew-leaf.py public** from **examples/cluster** with access to the authority secret, the public certificate secrets in `public_endpoints.certificate_secret_arns` and ACM. The script issues a new certificate from the cluster CA and reimports it under the same ACM ARN. The public listeners present it without a Terraform change or a broker roll, and clients that trust the cluster CA need no update. Verify the presented expiry with `openssl s_client -connect <hostname>:<port> -servername <hostname>`. For an `imported` certificate, reimport the renewal with `aws acm import-certificate --certificate-arn` and the existing ARN. Using the same ARN keeps the Terraform configuration unchanged. Coordinate password rotations with live RabbitMQ users, consuming clients, bootstrap definitions and Secrets Manager. Maintain the same cookie across all running members.

## Resizing EC2 instances

Set **broker_instance_type** for the initial fleet and **monitoring_instance_type** separately for Prometheus and Grafana. For a running cluster, leave the broker default at its current value and add one entry, for example `broker_instance_type_overrides = { rmq-2 = "r7i.xlarge" }`. Confirm that the target x86-64 Nitro type is offered in that node's AZ. Drain the selected broker as described above, review the Terraform plan for exactly one broker resize, then apply. EC2 can stop and start the instance during the change. Revive the broker, verify replicas have caught up and run the smoke test before adding the next override. Once all brokers use the new size, set the default to that size and remove matching overrides in the same plan.

Changing **monitoring_instance_type** can briefly interrupt scraping, dashboards and SSM forwarding. Reopen tunnels after the instance returns and check the Prometheus Targets page. The separate data volume holds the existing metrics and Grafana database.

## Backup and recovery

DLM takes daily encrypted EBS snapshots with 14 restore points. Individual live volume snapshots can represent different moments in a distributed write. For a coordinated full-cluster recovery point, pause publishers, settle confirms and deliveries, export definitions to restricted encrypted storage, stop all brokers cleanly within a maintenance window, and snapshot **every** data volume. Record the node-to-volume mapping, AZs, RabbitMQ image digest, cookie, required secrets and secret versions. Protect the recovery set and the Terraform backend and rehearse restoring within your RTO/RPO. An export contains topology and potentially credential material. Queue messages reside on the broker data volumes. [RabbitMQ backup and restore](https://www.rabbitmq.com/docs/backup)

- **Failed EC2 instance with a healthy data disk.** Use the single-instance replacement above. Monitor that the original encrypted volume attaches before RabbitMQ starts.
- **Lost data disk with surviving quorum.** Fence the old host. Inspect quorum queue membership, make a backup, then use RabbitMQ's node replacement procedure to remove stale membership and add a clean node. Restore quorum replication and verify all affected queues. A blank seed disk needs deliberate recovery with the surviving cluster before starting it as the seed. [RabbitMQ clustering](https://www.rabbitmq.com/docs/clustering)
- **Full-cluster restore.** Use an isolated network and a distinct Terraform state. Preserve the original cluster domain/node names, version, cookie and matching TLS identities. Restore each coordinated snapshot into its designated AZ, adopt the restored disks into the recovery Terraform state at their matching broker addresses, and review the plan before attaching them. Keep application routes closed while the cluster recovers. Start the last cleanly stopped member first where required by the source version. Verify membership, permissions, queue counts, replicas and application processing before releasing clients.
- **Retirement.** Stop traffic, reconcile queues, and retain a verified backup plus the credentials needed to restore it. A full `terraform destroy` deletes the broker and monitoring data volumes. To retain any of them outside the stack, record their IDs and explicitly remove just those volume addresses from state before reviewing the teardown plan. Keep snapshot and Secrets Manager recovery windows in the decommissioning record.
