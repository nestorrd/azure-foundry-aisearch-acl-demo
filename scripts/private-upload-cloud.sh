#!/bin/bash
set -euo pipefail
python3 - <<'PY' > /dev/ttyS0 2>&1
import base64
import datetime
import ipaddress
import json
import socket
import time
import urllib.error
import urllib.parse
import urllib.request

config = __CONFIG__
host = config["account"] + ".blob.core.windows.net"
imds = "http://169.254.169.254/metadata/identity/oauth2/token?"
imds += urllib.parse.urlencode({"api-version": "2018-02-01", "resource": "https://storage.azure.com/",
                                "client_id": config["clientId"]})
pending = dict(config["files"])
for attempt in range(45):
    try:
        addresses = socket.getaddrinfo(host, 443, socket.AF_INET)
        if not addresses or any(ipaddress.ip_address(a[4][0]) not in ipaddress.ip_network("10.90.0.64/26") for a in addresses):
            raise RuntimeError("Blob DNS has not resolved to the private endpoint")
        with urllib.request.urlopen(urllib.request.Request(imds, headers={"Metadata": "true"}), timeout=10) as response:
            token = json.load(response)["access_token"]
        for name, encoded in list(pending.items()):
            url = f"https://{host}/{config['container']}/{urllib.parse.quote(name, safe='')}"
            from email.utils import format_datetime
            headers = {"Authorization": f"Bearer {token}", "x-ms-version": "2023-11-03",
                       "x-ms-date": format_datetime(datetime.datetime.now(datetime.timezone.utc), usegmt=True),
                       "x-ms-blob-type": "BlockBlob", "Content-Type": "application/octet-stream"}
            request = urllib.request.Request(url, data=base64.b64decode(encoded), headers=headers, method="PUT")
            with urllib.request.urlopen(request, timeout=20) as response:
                if response.status != 201:
                    raise RuntimeError(f"Unexpected Blob status {response.status}")
            del pending[name]
        print("RAG_UPLOAD_COMPLETE", flush=True)
        break
    except urllib.error.HTTPError as error:
        print(f"RAG_UPLOAD_RETRY {error.code} {error.headers.get('x-ms-error-code', '')}", flush=True)
    except (OSError, RuntimeError) as error:
        print(f"RAG_UPLOAD_RETRY {type(error).__name__}: {error}", flush=True)
    time.sleep(15)
else:
    raise SystemExit("RAG_UPLOAD_FAILED")
PY
