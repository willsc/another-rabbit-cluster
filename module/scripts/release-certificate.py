#!/usr/bin/env python3
"""Delete the module's imported public certificate from ACM once the load balancer releases it."""
import os
import sys
import time

from initialize import AwsError, acm


def release(arn, attempts=30, delay=10):
    """Return True once the certificate is deleted or already gone, False if it stays in use."""
    region = arn.split(":")[3]
    for attempt in range(attempts):
        try:
            acm(region, "delete-certificate", "--certificate-arn", arn, missing_ok=True)
            return True
        except AwsError as exc:
            # Listener removal takes a short time to release the certificate.
            if exc.code != "ResourceInUseException":
                raise
        if attempt + 1 < attempts:
            time.sleep(delay)
    return False


if __name__ == "__main__":
    arn = os.environ["RMQ_CERTIFICATE_ARN"]
    if not release(arn):
        sys.exit(f"{arn} is still in use. Detach it, then run aws acm delete-certificate for it.")
    print(f"Deleted the imported public certificate {arn}.")
