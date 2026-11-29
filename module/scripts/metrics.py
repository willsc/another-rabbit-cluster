"""Send per-broker certificate lifetime and available data disk space to CloudWatch."""
import json
import shutil
import subprocess
from datetime import datetime, timezone
from pathlib import Path

import boto3


def main():
    cfg = json.loads(Path("/opt/rmq/node.json").read_text())
    dimensions = [{"Name": "Domain", "Value": cfg["domain"]}, {"Name": "Broker", "Value": cfg["host"]}]
    free = shutil.disk_usage("/srv/rabbitmq").free
    metrics = [{"MetricName": "DataDiskFreeBytes", "Dimensions": dimensions, "Value": free, "Unit": "Bytes"}]
    if cfg.get("tls_enabled", True):
        end = subprocess.check_output(["openssl", "x509", "-enddate", "-noout", "-in",
                                       "/opt/rmq/config/tls/cert.pem"], text=True)
        expiry = datetime.strptime(end.strip().split("=", 1)[1], "%b %d %H:%M:%S %Y GMT").replace(tzinfo=timezone.utc)
        metrics.append({"MetricName": "CertificateDaysRemaining", "Dimensions": dimensions,
                        "Value": (expiry - datetime.now(timezone.utc)).total_seconds() / 86400})
    boto3.client("cloudwatch", region_name=cfg["region"]).put_metric_data(Namespace="RabbitMQ/EC2", MetricData=metrics)


if __name__ == "__main__":
    main()
