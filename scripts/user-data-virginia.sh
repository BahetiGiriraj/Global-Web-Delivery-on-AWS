#!/bin/bash
# EC2 user data for the secondary web server (N. Virginia, us-east-1).
# AMI: Amazon Linux 2023. Runs once, as root, at first boot.
#
# What it does:
#   1. Installs the Nginx web server.
#   2. Writes a small HTML page that names the server and region, so each
#      Route 53 routing policy can be checked by opening the page.
#   3. Enables Nginx at boot and starts it immediately.
#
# Paste this into: EC2 > Launch instances > Advanced details > User data.
# The shebang must stay on the first line of the file.

set -euo pipefail

dnf install -y nginx

cat <<'HTML' > /usr/share/nginx/html/index.html
<!DOCTYPE html>
<html>
<head>
    <title>Secondary - N. Virginia</title>
</head>
<body style="font-family:Arial;text-align:center;padding:80px">
    <h1>Secondary - N. Virginia</h1>
    <p>Route 53 routing endpoint</p>
    <p>Region: us-east-1</p>
</body>
</html>
HTML

systemctl enable --now nginx