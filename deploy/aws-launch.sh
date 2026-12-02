#!/usr/bin/env bash
# Launches the EC2 server with the AWS CLI (run on YOUR laptop, with `aws configure` done).
#   ./deploy/aws-launch.sh                 # defaults: ap-south-1, t3.small
#   REGION=us-east-1 INSTANCE_TYPE=t3.micro KEY_NAME=my-key ./deploy/aws-launch.sh
# Creates: key pair (if missing), security group (22 from YOUR IP only, 80, 443), instance, Elastic IP.
# Cost: t3.small is about $15/month (t3.micro is free-tier eligible but tight on memory). Delete when done:
#   see "Clean up" in README.md
set -euo pipefail
REGION=${REGION:-ap-south-1}
INSTANCE_TYPE=${INSTANCE_TYPE:-t3.small}
KEY_NAME=${KEY_NAME:-quicknotes-key}
NAME=${NAME:-quicknotes-prod}
HERE="$(cd "$(dirname "$0")" && pwd)"
aws() { command aws --region "$REGION" "$@"; }

MY_IP=$(curl -s https://checkip.amazonaws.com | tr -d '\n')
[[ "$MY_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || { echo "Could not detect your public IP"; exit 1; }

if ! aws ec2 describe-key-pairs --key-names "$KEY_NAME" >/dev/null 2>&1; then
  aws ec2 create-key-pair --key-name "$KEY_NAME" --key-type ed25519 --query KeyMaterial --output text > "$KEY_NAME.pem"
  chmod 400 "$KEY_NAME.pem"; echo "Created key pair -> ./$KEY_NAME.pem (keep it secret, never commit it)"
fi

VPC=$(aws ec2 describe-vpcs --filters Name=isDefault,Values=true --query 'Vpcs[0].VpcId' --output text)
SG=$(aws ec2 describe-security-groups --filters "Name=group-name,Values=$NAME-sg" --query 'SecurityGroups[0].GroupId' --output text)
if [ "$SG" = "None" ]; then
  SG=$(aws ec2 create-security-group --group-name "$NAME-sg" --description "QuickNotes web + ssh" --vpc-id "$VPC" --query GroupId --output text)
  aws ec2 authorize-security-group-ingress --group-id "$SG" --protocol tcp --port 22  --cidr "$MY_IP/32" >/dev/null
  aws ec2 authorize-security-group-ingress --group-id "$SG" --protocol tcp --port 80  --cidr 0.0.0.0/0 >/dev/null
  aws ec2 authorize-security-group-ingress --group-id "$SG" --protocol tcp --port 443 --cidr 0.0.0.0/0 >/dev/null
fi
echo "Security group $SG: SSH only from $MY_IP, HTTP/HTTPS from anywhere"

AMI=$(aws ssm get-parameter --name /aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id --query Parameter.Value --output text)
ID=$(aws ec2 run-instances --image-id "$AMI" --instance-type "$INSTANCE_TYPE" --key-name "$KEY_NAME" \
  --security-group-ids "$SG" --user-data "file://$HERE/ec2-user-data.sh" \
  --metadata-options HttpTokens=required,HttpEndpoint=enabled \
  --block-device-mappings 'DeviceName=/dev/sda1,Ebs={VolumeSize=20,VolumeType=gp3,Encrypted=true}' \
  --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$NAME}]" \
  --query 'Instances[0].InstanceId' --output text)
echo "Launched $ID, waiting until it is running..."
aws ec2 wait instance-running --instance-ids "$ID"

ALLOC=$(aws ec2 allocate-address --domain vpc --query AllocationId --output text)
aws ec2 associate-address --instance-id "$ID" --allocation-id "$ALLOC" >/dev/null
IP=$(aws ec2 describe-addresses --allocation-ids "$ALLOC" --query 'Addresses[0].PublicIp' --output text)

cat <<MSG

Server ready (bootstrap takes about 2 more minutes).
  Instance : $ID      Elastic IP: $IP      Allocation: $ALLOC
  SSH      : ssh -i $KEY_NAME.pem ubuntu@$IP

Add these GitHub repo secrets (Settings -> Secrets and variables -> Actions):
  EC2_HOST     = $IP
  EC2_USER     = deploy
  EC2_SSH_KEY  = (contents of $KEY_NAME.pem)
Optional: DOMAIN (point its DNS A record to $IP), SLACK_WEBHOOK_URL
Then push to main: the pipeline builds, tests and deploys. Live URL: http://$IP
MSG
