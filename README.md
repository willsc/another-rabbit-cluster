# Terraform module for RabbitMQ on EC2

This Terraform module deploys RabbitMQ on private EC2 instances. Access is internal by default. Optional internet access publishes AMQP, the management UI/API, Prometheus, Grafana and individual broker metrics through an additional Network Load Balancer. TLS is enabled by default. A private monitoring host runs Prometheus and Grafana and provides SSM access for the cluster smoke test.

| Layout | Brokers | Placement | Availability of a fully replicated quorum queue |
| --- | --- | --- | --- |
| Multi-AZ, default | 3 | 1 per AZ across 3 AZs | Continues after loss of any 1 AZ |
| Multi-AZ | 5 | 2 / 2 / 1 across 3 AZs | Continues after loss of any 1 AZ |
| Single-AZ | 3 or 5 | All in 1 AZ | Tolerates loss of 1 or 2 brokers respectively. An AZ outage interrupts service. |

Each broker has a stable private IP, private DNS name and an independent encrypted gp3 data volume. Destroying the cluster also deletes the broker and monitoring data volumes. Durable queues default to quorum, with a target replica count equal to the cluster size. Applications should use persistent messages, publisher confirms, manual consumer acknowledgements and reconnect logic. Check actual queue membership before relying on the failure tolerances above. [RabbitMQ quorum queues](https://www.rabbitmq.com/docs/quorum-queues)

## Use from a Terraform project

The cluster module lives in **module/**. The snippet below assumes that directory is alongside your root configuration. The module inherits the caller's AWS provider and region. The caller owns backend configuration, AWS credentials and provider version selection.

~~~hcl
provider "aws" {
  region = "eu-west-1"
}

module "rabbitmq" {
  source = "./module"

  name               = "rmq-prod"
  vpc_cidr           = "10.84.0.0/16"
  multi_az           = true
  tls_enabled        = true
  availability_zones = ["eu-west-1a", "eu-west-1b", "eu-west-1c"]
  node_count         = 3
  tags               = { Team = "messaging" }
}

output "amqp_endpoint" {
  value = module.rabbitmq.amqp_endpoint
}
~~~

For a single AZ, set **multi_az = false** and supply one AZ, or omit **availability_zones** for automatic placement. To target an aliased provider, pass **providers = { aws = aws.target }** in the module block. Each instance creates a dedicated VPC. Give each cluster its own name and non-overlapping CIDR when calling the module more than once.

| Module inputs | Purpose |
| --- | --- |
| name, vpc_cidr, multi_az, availability_zones, node_count | Cluster identity, VPC and placement. Defaults are rmq-prod, 10.84.0.0/16 and three brokers across three AZs. |
| `tls_enabled` | Enables TLS for AMQP, management, broker metrics and inter-node traffic. Defaults to true. |
| `use_prefixed_ports` | Adds a leading 1 to the client and monitoring UI ports shown below. Defaults to false. |
| `broker_instance_type`, `broker_instance_type_overrides`, `monitoring_instance_type` | Set the default broker size, per-broker sizes and monitoring host size. |
| `data_gib`, `rabbitmq_image` | Encrypted gp3 capacity in GiB per broker and the digest-pinned RabbitMQ image. |
| `amqps_client_cidrs`, `ui_client_cidrs` | Routed IPv4 sources allowed to reach each internal listener. |
| `public_access` | Optional public Route 53 zone, public certificate source (ACM-issued, self-signed or imported) and separate IPv4 allowlists for AMQP, management and monitoring. Omit for internal-only access. |
| `alarm_action_arns`, `tags` | Alert destinations and additional AWS resource tags. |
| `source_network`, `source_amqps_cidrs`, `source_amqps_port`, `migration_source_ca_pem` | Connectivity and CA trust for migration from the source cluster. |

Use `module.rabbitmq.amqp_endpoint` and `module.rabbitmq.ui_url` for client connections, and `module.rabbitmq.monitoring` for the Prometheus and Grafana tunnels. The module also exposes broker identities, network details and secret ARNs. [Input definitions](module/variables.tf) · [Output definitions](module/outputs.tf)

## Connection ports

| Endpoint | Standard port | With `use_prefixed_ports = true` | Destination |
| --- | ---: | ---: | --- |
| AMQPS with TLS | 5671 | 15671 | Broker 5671 |
| Management HTTPS with TLS | 443 | 1443 | Broker 15671 |
| AMQP with TLS off | 5672 | 15672 | Broker 5672 |
| Management HTTP with TLS off | 80 | 180 | Broker 15672 |
| Prometheus UI/API and public broker metrics | 9090 | 19090 | Monitoring host |
| Grafana UI/API | 3000 | 13000 | Monitoring host |

The load balancers translate the client ports. Peer discovery, Erlang distribution and per-broker metrics use their native ports. TLS enables mutual authentication for inter-node traffic. When switching the prefix on a running cluster, coordinate the listener change with clients and migration runners. Use the updated Terraform endpoint and tunnel outputs after apply.

With TLS off, credentials and messages travel in cleartext. Use a trusted private network. The same client CIDR allowlists apply in both modes. **amqp_endpoint** returns the selected URI, and **amqps_endpoint** remains a compatibility alias. On a running cluster, changing modes replaces the broker and smoke-test EC2 hosts while retaining the broker data volumes. Schedule a maintenance window or migrate to a second cluster. [Transport change procedure](docs/operations.md#changing-the-transport-on-a-running-cluster)

## Internet-facing deployment

For internal-only access, omit `public_access` or set it to `null`. For internet access, add the following to the cluster example’s `terraform.tfvars` or to your module call. Replace the example zone with an existing, publicly delegated Route 53 zone in the deployment account. Replace each example network with the public egress CIDRs of the clients that need that service.

~~~hcl
tls_enabled = true
public_access = {
  zone_name        = "example.com"
  amqp_cidrs       = ["198.51.100.0/24"]
  management_cidrs = ["203.0.113.8/32"]
  monitoring_cidrs = ["203.0.113.8/32"]
}
~~~

For a cluster named `rmq-prod`, Terraform creates `rmq-prod.example.com` and a public NLB in the selected AZs. Each allowlist defaults to empty. In TLS mode the public listeners terminate TLS with the certificate selected below and re-encrypt the backend connections. Allow the deployment identity to manage ACM certificates and records in that public zone. With `tls_enabled = false`, public connections use plaintext, including credentials, and the certificate settings are ignored. [AWS Network Load Balancer listeners](https://docs.aws.amazon.com/elasticloadbalancing/latest/network/load-balancer-listeners.html)

### Public certificate

Set `certificate_source` in `public_access` to choose the certificate the public NLB presents. All three modes serve `<name>.<zone_name>`.

| `certificate_source` | Certificate | Clients trust | Renewal |
| --- | --- | --- | --- |
| `acm` (default) | Amazon-issued, validated by a DNS record that Terraform creates in the zone | Public trust stores | Automatic while the validation record remains |
| `self_signed` | Issued by the cluster's private CA, which also signs the broker certificates | The cluster CA from the admin secret | `renew-leaf.py public` reimports under the same ARN |
| `imported` | The ACM certificate at `certificate_arn`, from any CA, including a self-signed certificate | The CA that issued it | Reimport into the same ARN before it expires |

~~~hcl
public_access = {
  zone_name          = "example.com"
  certificate_source = "self_signed"
  amqp_cidrs         = ["198.51.100.0/24"]
}
~~~

For `self_signed`, the initializer issues an RSA 2048 certificate from the cluster CA, stores it in Secrets Manager and imports it into ACM with the AWS CLI. Terraform reads only the certificate's public half and its ARN, so state never holds the private key. This CA is not publicly trusted. [Export it](#connect-and-verify) and add it to each client's trust store, including the browsers used for the management UI and Grafana. Clients that already trust the cluster CA for the private endpoints accept the public hostname without changes. Switching to another source or removing public access deletes the imported certificate once the listeners release it.

For `imported`, supply a certificate for `<name>.<zone_name>` that is already in ACM in the deployment region. NLB TLS listeners accept RSA keys up to 3072 bits and ECDSA P-256, P-384 and P-521 keys. To import a certificate from your own CA or a self-signed one, run the command below. Omit `--certificate-chain` for a self-signed certificate.

~~~bash
aws acm import-certificate --region eu-west-1 --certificate fileb://cert.pem \
  --private-key fileb://key.pem --certificate-chain fileb://chain.pem
~~~

ACM renews only the certificates it issues. For `self_signed` and `imported`, a CloudWatch alarm notifies **alarm_action_arns** 30 days before the public certificate expires. [Renewal procedure](docs/operations.md#rolling-maintenance-and-tls) · [ACM import prerequisites](https://docs.aws.amazon.com/acm/latest/userguide/import-certificate-prerequisites.html)

After apply, run `terraform output -json public_endpoints` in the cluster example. It also reports `certificate_source` and `certificate_arn`. Use the returned AMQP URI and management URL with your RabbitMQ login. Public Prometheus uses HTTP Basic authentication with the credentials referenced by `prometheus_secret_arn`. The same credentials authorize each URL in `broker_metrics`, so external scrapers can target every broker individually. Grafana uses its own login, initially supplied by `grafana_secret_arn`. The standard and prefixed ports above apply to all public listeners.

The private endpoints, per-node scrapes and SSM tunnels are also available in public mode. Enabling or disabling public access replaces the monitoring instance to install or remove its public proxy and reattaches its data disk. Expect a brief interruption to monitoring and tunnels. To return to internal-only access, remove the block and apply the reviewed plan.

## Deploy the example

The [cluster example](examples/cluster/main.tf) is a complete caller. The deployment and SSM commands below assume you are working in **examples/cluster**. When integrating into an existing Terraform project, run those commands in your own root and expose the module outputs you use.

Use Terraform 1.10+ (1.x) with the supplied S3 backend example, AWS CLI v2, Python 3.9+ with the cryptography package, and a deployment identity with permissions for VPC, EC2, ELBv2, IAM/PassRole, Route 53, Secrets Manager, SSM parameter lookup, CloudWatch, Logs and DLM. Use the same AWS account and credentials for Terraform and the CLI. SSM sessions from a workstation also require the Session Manager plugin.

1. Choose an AWS region, unique cluster name, non-overlapping VPC CIDR, and one or three standard AZs. The module creates its own VPC, private subnets and a zonal NAT gateway in each selected AZ. NAT provides access to Ubuntu repositories, the container registry and AWS APIs. Select x86-64 Nitro instances for the Ubuntu 26.04 AMI and EBS NVMe device mapping.
2. Copy the example and set the application and operator CIDRs that can reach each endpoint. Initially only the private SSM test host has access. Configure an SNS topic in **alarm_action_arns** with a confirmed on-call subscription. Check major cost items before apply, including 3 or 5 brokers, one monitoring/SSM host, data disks, two internal NLBs, the optional public NLB, zonal NAT gateways, cross-AZ traffic and snapshots.
3. Copy **backend.tf.example** to **backend.tf**. Set the region, a unique state key and an existing private, versioned state bucket accessible only to the deployment team. The example enables S3 encryption and state locking. Edit both configuration files before initialization. [Terraform S3 backend](https://developer.hashicorp.com/terraform/language/backend/s3)

~~~bash
cd examples/cluster  # from the repository checkout
cp -n terraform.tfvars.example terraform.tfvars
cp -n backend.tf.example backend.tf
# Set your account-specific values in both files before continuing.
aws sts get-caller-identity
terraform init
terraform validate
terraform plan -out=cluster.tfplan
terraform show cluster.tfplan
terraform apply cluster.tfplan
~~~

For a three-node multi-AZ deployment in Ireland, use the following settings in **terraform.tfvars**.

~~~hcl
region             = "eu-west-1"
name               = "rmq-prod"
vpc_cidr           = "10.84.0.0/16"
multi_az           = true
availability_zones = ["eu-west-1a", "eu-west-1b", "eu-west-1c"]
node_count         = 3
~~~

Keep zone ordering fixed after provisioning. To change a live cluster's AZ layout, deploy a second stack with its own name, CIDR and state, then use the [migration runbook](docs/migration.md). EBS volumes belong to one AZ.

If your existing module block points to the repository root, add `/module` to a local source path. For a Git source, insert `//module` after the repository URL and before any `?ref=` query. Run `terraform init` in the caller. Keeping the same module label and instance keys preserves the Terraform resource addresses.

If you previously applied the standalone root, point the example at the **same** backend, key and workspace, and retain the same inputs. Its [state moves](examples/cluster/moved.tf) map existing resources under **module.rabbitmq**. Review the plan for moves and investigate any unexpected replacement before applying. A custom module label requires matching addresses in those moves.

The default broker image pins RabbitMQ 4.4.1 and its Erlang runtime by digest. The initializer creates a private cluster CA, one TLS key per node, an Erlang cookie and separate admin, monitoring and smoke-test credentials. With a `self_signed` public certificate it also issues that certificate and imports it into ACM. It writes secret values directly to Secrets Manager. Terraform state, outputs and EC2 user data contain references and public configuration. Each broker can read its own runtime secret. The monitoring host can read its smoke-test and Grafana credentials and, in public mode, its Prometheus credentials. Access to the CA signing secret is reserved for PKI operators. [RabbitMQ release lifecycle](https://www.rabbitmq.com/release-information)

## Choose EC2 instance types

The module and the cluster example accept the same sizing inputs. Choose x86-64 Nitro types available in the selected AZs. For example, these settings deploy `m7i.xlarge` brokers, give `rmq-2` more memory, and run Prometheus and Grafana on an `m7i.large`.

~~~hcl
broker_instance_type           = "m7i.xlarge"
broker_instance_type_overrides = { rmq-2 = "r7i.xlarge" }
monitoring_instance_type       = "m7i.large"
~~~

On a running cluster, resizing can stop EC2 instances. Stage changes one broker per apply and verify quorum between resizes. [Rolling resize procedure](docs/operations.md#resizing-ec2-instances)

## Connect and verify

Apply finishes before broker bootstrap. Get the endpoints and the command that starts an SSM session on the private test host.

~~~bash
terraform output -raw amqp_endpoint
terraform output -raw ui_url
terraform output -raw test_login
~~~

Run the printed login command. On the test host use **rmq-smoke --nodes 3** (or **5**). It verifies certificate trust when TLS is enabled, exact membership and queue replicas, then publishes, confirms, consumes and acknowledges a persistent message through the load balancers. For bootstrap issues, inspect **journalctl -u rmq-bootstrap** on the affected host.

For TLS clients, export the public CA on an authorized workstation. Retrieve the admin password through your approved Secrets Manager workflow and create a separate least-privilege RabbitMQ login and vhost for each application.

~~~bash
aws secretsmanager get-secret-value --region "$(terraform output -raw region)" \
  --secret-id "$(terraform output -raw admin_secret_arn)" --query SecretString --output text \
  | jq -r .ca > green-ca.pem
terraform output -raw ui_tunnel
~~~

Run the printed tunnel command. Use **https://localhost:8443/** with the CA trusted in your browser profile for TLS, or **http://localhost:8080/** for plaintext. For direct connections, route your application or VPN network to the private subnets, arrange private DNS resolution and allow its source CIDR. TLS clients must validate the certificate hostname. Use the application DNS name from Terraform. A new DNS alias requires corresponding certificate SANs.

## Access Prometheus and Grafana

From the cluster example, print the Grafana tunnel command, browser URL and Secrets Manager ARN. Run the printed tunnel command in a separate terminal. Open the URL, sign in with the credentials at that ARN and select **Dashboards → RabbitMQ cluster**. For Prometheus, use `.tunnels.prometheus` and `.prometheus_url` from the same output.

~~~bash
terraform output -json monitoring | jq -r '.tunnels.grafana, .grafana_url, .grafana_secret_arn'
~~~

Prometheus scrapes each broker every 15 seconds, using HTTPS and the cluster CA when TLS is enabled. The dashboard shows per-broker availability, queued messages, connections and disk capacity. Both services run on a single host in the first selected AZ. An outage there interrupts monitoring while a multi-AZ broker quorum can continue serving traffic. [Monitoring operations](docs/operations.md#monitoring-and-diagnosis)

## Migrate and operate

- [Migration runbook](docs/migration.md) shows how to call the optional [migration module](migration/main.tf) from a separate root for per-vhost topology, classic-to-quorum conversion, moving queued messages with publisher confirms, count reconciliation, cutover and rollback.
- [Operations runbook](docs/operations.md) covers alerting, upgrades, certificate rotation, backups, restore and production acceptance.
- Run the local checks below from the repository checkout. They use mocked Terraform plans and disposable RabbitMQ containers. The three-node suite also runs a Terraform cutover from RabbitMQ 4.3.7 to 4.4.1 between independent clusters and verifies message counts, bodies, headers and IDs. Docker tests require access to the Docker daemon and permission to set test directory ownership for the broker and monitoring containers. The suite checks real Prometheus scrapes, alert rules and Grafana dashboard queries. Add `--public-access` on a Linux host with NGINX and OpenSSL to exercise the public monitoring proxy, authentication and per-broker metrics on loopback.

~~~bash
terraform fmt -recursive -check
terraform -chdir=module init -backend=false
terraform -chdir=module validate
terraform -chdir=module test
terraform -chdir=examples/cluster init -backend=false
terraform -chdir=examples/cluster test
python3 -m unittest discover -s tests
python3 -m pip download --no-deps -d /tmp/rmq-wheel pika==1.3.2
python3 tests/integration.py --nodes 3 --pika-wheel /tmp/rmq-wheel/pika-1.3.2-py3-none-any.whl
python3 tests/integration.py --nodes 3 --prefixed-ports --no-tls --pika-wheel /tmp/rmq-wheel/pika-1.3.2-py3-none-any.whl
python3 tests/integration.py --nodes 5 --pika-wheel /tmp/rmq-wheel/pika-1.3.2-py3-none-any.whl
~~~
