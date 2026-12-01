# Global Web Delivery on AWS

Multi-region DNS routing with automatic failover, a CloudFront CDN in front of a private S3 origin, HTTPS with ACM, and an AWS WAF rule that blocks unwanted traffic. Built and tested on AWS with a domain registered at GoDaddy.

**Stack:** Amazon Route 53 · Amazon EC2 · Amazon S3 · Amazon CloudFront · AWS Certificate Manager · AWS WAF · AWS Systems Manager · Nginx · GoDaddy DNS

Detailed lab notes with every console step: [Notion write-up](https://aws-projects-blogs.notion.site/Implementation-of-Global-Web-Hosting-Intelligent-DNS-Routing-and-Edge-Security-Using-AWS-429d984f3d9480629b38d4321ee96430)

---

## The problem

Take a small business or a student startup with customers in India and the United States. The whole website runs on one server in one region. That setup fails in predictable ways:

| Problem | What it looks like in practice |
|---|---|
| **Distance** | A visitor in the US waits on every request to a server in Mumbai, and the reverse. |
| **Single point of failure** | When the server or its region goes down, the site is down until someone notices and repoints DNS by hand. |
| **Exposed storage** | Static files sit in a public S3 bucket, so anyone can read them directly and bypass any protection placed in front. |
| **No encryption** | The site is served over plain HTTP, and browsers flag it as not secure. |
| **Unwanted traffic** | There is no way to turn away a misbehaving client before it reaches the application. |

This project builds the standard AWS answer to each of them.

## What this project delivers

| Problem | Solution in this project | Services |
|---|---|---|
| Distance | Static content is cached at edge locations close to the visitor. DNS can also send each visitor to the nearest region. | CloudFront, Route 53 latency routing |
| Single point of failure | Health checks watch both regions. When the primary fails, DNS answers switch to the secondary automatically. | Route 53 health checks, failover routing |
| Exposed storage | The S3 bucket stays private. Only the CloudFront distribution can read it, through Origin Access Control. | S3, CloudFront OAC |
| No encryption | A public certificate is attached to the custom domain, and HTTP requests are redirected to HTTPS. | ACM, CloudFront |
| Unwanted traffic | A Web ACL in front of CloudFront blocks requests from a chosen IP address. | AWS WAF |

Along the way the project also compares the four main Route 53 routing policies (simple, weighted, latency, failover) on two real servers in different regions.

## Architecture

**DNS routing and failover.** A subdomain is delegated from GoDaddy to a Route 53 hosted zone. Records in that zone point to two Nginx servers, one in Mumbai and one in N. Virginia. Route 53 health checks probe both servers.

```mermaid
flowchart LR
    U(["User"]) --> GD["GoDaddy DNS<br/>NS records delegate<br/>lab.example.com"]
    GD --> R53["Route 53 hosted zone<br/>lab.example.com"]
    R53 -->|"simple, weighted,<br/>latency, failover"| M["EC2 + Nginx<br/>Mumbai (ap-south-1)"]
    R53 -->|"simple, weighted,<br/>latency, failover"| V["EC2 + Nginx<br/>N. Virginia (us-east-1)"]
    HC["Route 53<br/>health checks"] -.->|"HTTP :80"| M
    HC -.->|"HTTP :80"| V
```

**Content delivery and edge security.** The custom domain is a CNAME at GoDaddy that points to CloudFront. CloudFront serves a private S3 bucket and signs its requests with OAC.

```mermaid
flowchart LR
    U(["User"]) -->|"HTTPS"| GD["GoDaddy DNS<br/>cdn.example.com (CNAME)"]
    GD --> CF["CloudFront<br/>ACM certificate"]
    WAF["AWS WAF<br/>Web ACL"] -.->|"inspects requests"| CF
    CF -->|"OAC, SigV4"| S3[("Private S3 bucket<br/>ap-south-1")]
```

## Implementation

Every step below was done in the AWS console. The full click-by-click version is in the Notion write-up linked at the top. Placeholders such as `<MUMBAI_IP>` stand in for values that are specific to my account.

### 1. TLS certificate (ACM)

The certificate is requested in **us-east-1**, the only region CloudFront reads certificates from, for the name `cdn.example.com` using DNS validation. ACM returns a CNAME name and value, and that record is added in GoDaddy exactly as given. The certificate stays pending until the record is visible, then changes to Issued. The validation record has to stay in place so ACM can renew the certificate later.

![ACM validation record added in GoDaddy](docs/images/01-acm-dns-validation.png)

### 2. Regional web servers (EC2)

Two `t3.micro` instances on Amazon Linux 2023, one in Mumbai (`ap-south-1`) and one in N. Virginia (`us-east-1`), each in a public subnet with its own security group that allows HTTP on port 80. Port 80 is open because the Route 53 health checkers have to reach the servers. Each server installs Nginx at boot and serves a page that names its region, using these user data scripts:

- [`scripts/user-data-mumbai.sh`](scripts/user-data-mumbai.sh)
- [`scripts/user-data-virginia.sh`](scripts/user-data-virginia.sh)

The instances have no key pair. Shell access goes through Session Manager, which needs an instance profile with the `AmazonSSMManagedInstanceCore` policy.

### 3. Route 53 hosted zone and delegation

A public hosted zone is created for the subdomain `lab.example.com`. Its four name server values are added in GoDaddy as NS records for the `lab` host, so Route 53 answers all DNS queries for that subdomain while the rest of the domain stays in GoDaddy.

![Route 53 hosted zone](docs/images/02-route53-hosted-zone.png)

### 4. Routing policies

All records are type A with a TTL of 60 seconds, so changes show up quickly during testing.

| Record name | Routing policy | Value | Health check |
|---|---|---|---|
| `primary` | Simple | `<MUMBAI_IP>` | none |
| `secondary` | Simple | `<VIRGINIA_IP>` | none |
| `weighted` (ID `Mumbai-70`) | Weighted, weight 70 | `<MUMBAI_IP>` | none |
| `weighted` (ID `Virginia-30`) | Weighted, weight 30 | `<VIRGINIA_IP>` | none |
| `latency` (ID `Mumbai-Latency`) | Latency, ap-south-1 | `<MUMBAI_IP>` | none |
| `latency` (ID `Virginia-Latency`) | Latency, us-east-1 | `<VIRGINIA_IP>` | none |
| `app` (ID `Primary-Mumbai`) | Failover, primary | `<MUMBAI_IP>` | `Mumbai-Primary-HealthCheck` |
| `app` (ID `Secondary-Virginia`) | Failover, secondary | `<VIRGINIA_IP>` | `Virginia-Secondary-HealthCheck` |

What each policy does in this setup:

- **Simple:** one record, one answer. The baseline.
- **Weighted:** splits traffic 70/30 between regions. Resolver caching hides the split in a few quick tests, so the verification script queries the zone's name server directly.
- **Latency:** answers with the region that has the lowest network latency to the resolver asking.
- **Failover:** answers with the primary while its health check passes, and with the secondary when it does not.

Verify them with [`scripts/verify-dns.sh`](scripts/verify-dns.sh):

```bash
export DOMAIN=lab.example.com
./scripts/verify-dns.sh simple
./scripts/verify-dns.sh weighted
./scripts/verify-dns.sh latency
```

| Weighted routing | Latency routing |
|---|---|
| ![Weighted routing results](docs/images/03-weighted-routing-dig.png) | ![Latency routing result](docs/images/04-latency-routing-dig.png) |

### 5. Health checks and failover test

Two HTTP health checks, one per server, probe port 80 on path `/` every 30 seconds and mark a server unhealthy after 3 failures. That means detection takes at least 90 seconds, and clients can still hold the old answer for up to the 60 second TTL.

![Route 53 health checks](docs/images/05-health-checks.png)

To test failover, I stopped Nginx on the Mumbai server through Session Manager and left the instance running:

```bash
sudo systemctl stop nginx
```

Once the Mumbai health check turned Unhealthy, `app.lab.example.com` answered with the N. Virginia address instead of the Mumbai one.

```bash
./scripts/verify-dns.sh failover
```

| Health check Unhealthy | DNS answer after failover |
|---|---|
| ![Mumbai health check unhealthy](docs/images/06-failover-health-check-unhealthy.png) | ![DNS answer after failover](docs/images/07-failover-dns-result.png) |

### 6. Private S3 origin and CloudFront

The bucket is created in Mumbai with Block Public Access on, ACLs disabled, and SSE-S3 encryption. A single `index.html` is uploaded. The CloudFront distribution uses the bucket as its origin with a new Origin Access Control (sign requests, SigV4). The viewer protocol policy redirects HTTP to HTTPS, only GET and HEAD are allowed, and the cache policy is CachingOptimized.

The bucket policy lets only this distribution read objects. CloudFront's console offers to generate it:

```json
{
  "Version": "2012-10-17",
  "Statement": {
    "Sid": "AllowCloudFrontServicePrincipalReadOnly",
    "Effect": "Allow",
    "Principal": { "Service": "cloudfront.amazonaws.com" },
    "Action": "s3:GetObject",
    "Resource": "arn:aws:s3:::<BUCKET_NAME>/*",
    "Condition": {
      "StringEquals": {
        "AWS:SourceArn": "arn:aws:cloudfront::<ACCOUNT_ID>:distribution/<DISTRIBUTION_ID>"
      }
    }
  }
}
```

After uploading a changed file, an invalidation on path `/*` makes CloudFront fetch the new version instead of serving the cached one.

![CloudFront distribution](docs/images/08-cloudfront-distribution.png)

### 7. Custom domain over HTTPS

`cdn.example.com` is added to the distribution as an alternate domain name with the ACM certificate attached. After the distribution status returns to Deployed, a CNAME record is added in GoDaddy:

| Type | Host | Points to |
|---|---|---|
| CNAME | `cdn` | `<DISTRIBUTION_ID>.cloudfront.net` |

The site then loads at `https://cdn.example.com` with a valid certificate.

```bash
./scripts/verify-dns.sh cdn
```

![Site served over HTTPS on the custom domain](docs/images/09-custom-domain-https.png)

### 8. AWS WAF

A Web ACL in us-east-1 is associated with the CloudFront distribution. I added a custom rule of type IP set match with the action **Block**, using the public IP address of my own laptop, so the result is easy to test.

![WAF IP block rule](docs/images/10-waf-ip-block-rule.png)

Opening the custom domain from the blocked address returns a 403 response, while other clients still load the site.

![Blocked request](docs/images/11-waf-blocked-request.png)

## Security notes

- The S3 bucket is never public. Direct bucket URLs are denied, and the only allowed reader is this CloudFront distribution.
- Traffic from viewers to CloudFront is HTTPS only, with HTTP redirected.
- The servers have no SSH key and no port 22. Administration goes through Session Manager.
- WAF inspects requests at the edge, before they reach the origin.
- The web servers accept HTTP from anywhere. That keeps the lab simple, but a production setup would restrict the source to the published Route 53 health checker ranges, or place the servers behind a load balancer.

## Limitations and next steps

This is a lab build. Moving it toward production would involve:

1. **Elastic IP addresses.** The records point to instance public IPs, which change when an instance is stopped and started. Elastic IPs or an Application Load Balancer with alias records would avoid that.
2. **Load balancers per region.** An ALB in each region with Route 53 alias records and health checks would give failover inside a region, not only between regions.
3. **WAF in Count mode first.** Run a new rule in Count mode, check the logs, then switch to Block. Add AWS managed rule groups and a rate-based rule.
4. **Monitoring.** CloudWatch alarms on the health checks and WAF logging to S3 or CloudWatch Logs.
5. **Infrastructure as code.** Rebuild the stack in Terraform or CDK so it deploys and tears down with one command.

## Lessons learned

- ACM certificates for CloudFront must be requested in us-east-1, whichever region the origin is in.
- A certificate stays in Pending validation until the GoDaddy CNAME is visible. DNS caching can make that take a while, so other work can go on in the meantime.
- Weighted routing does not look like 70/30 in a handful of lookups because of resolver caching. Querying the authoritative name server directly shows the real distribution.
- Failover is not instant. Health check interval, failure threshold, and TTL all add to the time before users reach the secondary.
- CloudFront serves cached content until it expires, so changed files need an invalidation.
- The validation CNAME at GoDaddy has to stay after the certificate is issued, or renewals fail.

## Cost and cleanup

The main cost drivers are the two EC2 instances, the Route 53 hosted zone and health checks, and the WAF Web ACL with its rules. CloudFront and S3 usage at this scale is small. Check current AWS pricing before you leave anything running.

Clean up in this order:

1. Remove the Web ACL association, then delete the Web ACL.
2. Disable and delete the CloudFront distribution.
3. Empty and delete the S3 bucket.
4. Delete the Route 53 records, the health checks, and the hosted zone.
5. Terminate both EC2 instances and delete their security groups.
6. Delete the ACM certificate.
7. In GoDaddy, delete the NS records for the `lab` subdomain, the `cdn` CNAME, and the ACM validation CNAME. Leaving the `cdn` CNAME behind after the distribution is deleted creates a dangling DNS record.

## Repository structure

```
.
├── README.md
├── docs/
│   └── images/             screenshots referenced above
└── scripts/
    ├── user-data-mumbai.sh
    ├── user-data-virginia.sh
    └── verify-dns.sh
```

## References

- [Amazon Route 53 documentation](https://docs.aws.amazon.com/Route53/)
- [Amazon CloudFront documentation](https://docs.aws.amazon.com/AmazonCloudFront/)
- [AWS Certificate Manager documentation](https://docs.aws.amazon.com/acm/)
- [AWS WAF documentation](https://docs.aws.amazon.com/waf/)

## Author

Giriraj Baheti
