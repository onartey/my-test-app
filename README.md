
---
# Production-Style GitOps Microservices on Amazon EKS (Beginner Guide)

Deploy the 11-service **Online Boutique** shop on AWS using Terraform, Amazon EKS, GitHub Actions, Argo CD, Prometheus, Grafana and the Elastic (ECK) stack.

Adapted from [laxmikantagiri/Production-Grade_GitOps-Driven_Microservices-Demo](https://github.com/laxmikantagiri/Production-Grade_GitOps-Driven_Microservices-Demo). Checked against AWS documentation in December 2026.

> **Cost warning:** EKS, EC2, NAT gateways, load balancers and EBS volumes are billed while they exist. Set an AWS Budget alert and run [Cleanup](#step-15-cleanup) when you finish.

---

## The big picture

```mermaid
flowchart LR
  Dev[Developer] -->|git push| GH[GitHub]
  GH --> CI[GitHub Actions: build, scan]
  CI -->|push image| GHCR[GHCR]
  GHCR --> IU[Argo CD Image Updater]
  IU -->|commit new tag| GH
  GH --> Argo[Argo CD]
  Argo --> EKS[Amazon EKS]
  User[User] --> R53[Route 53] --> ALB[Application Load Balancer] --> EKS
```

| Service | Language | Job |
|---|---|---|
| frontend | Go | Serves the website |
| cartservice | C# | Stores carts in Redis (the only persisted data) |
| productcatalogservice | Go | Lists products from a JSON file |
| currencyservice | Node.js | Converts currencies |
| paymentservice | Node.js | Mock card payment |
| shippingservice | Go | Mock shipping quote |
| emailservice | Python | Mock confirmation email |
| checkoutservice | Go | Coordinates the order |
| recommendationservice | Python | Suggests products |
| adservice | Java | Shows text ads |
| loadgenerator | Python (Locust) | Creates fake shopper traffic |

The services talk to each other over **gRPC** (a fast service-to-service protocol).

## Versions used

| Component | Version | Note |
|---|---|---|
| Amazon EKS (Kubernetes) | 1.36 | In standard support. 1.33 and 1.34 now cost extra (extended support) |
| AWS Load Balancer Controller | 3.6.3 | Version used in the AWS user guide |
| Gateway API CRDs | 1.6.0 | Matches the controller |
| Terraform | 1.11 or later | Native S3 state locking |
| trivy-action | 0.35.0 (pinned by SHA) | Most older tags were hijacked in March 2026 |
| Argo CD chart / Image Updater chart | 9.4.0 / 1.0.5 | From the original project. Check for newer |
| kube-prometheus-stack | 81.6.3 | From the original project. Check for newer |
| ECK operator / ECK charts | 3.3.0 / 0.18.0 | From the original project. Check for newer |

To check for newer chart versions: `helm search repo <repo>/<chart> --versions | head`

---

## Step 0: Prepare your laptop

**Why:** These command-line tools are your remote controls for AWS, infrastructure and Kubernetes.

**How:**

1. Install [AWS CLI v2](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html), the [Session Manager plugin](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html), [Terraform](https://developer.hashicorp.com/terraform/install) and Git.
2. Sign in with **IAM Identity Center** (temporary credentials, safer than long-lived access keys):

   ```bash
   aws configure sso
   export AWS_PROFILE=<your-profile-name>
   aws sts get-caller-identity
   ```

3. Fork the repository on GitHub, then clone **your fork**:

   ```bash
   git clone https://github.com/<GITHUB_USER>/Production-Grade_GitOps-Driven_Microservices-Demo.git
   cd Production-Grade_GitOps-Driven_Microservices-Demo
   ```

4. Set these variables (repeat in every new terminal, including on the bastion):

   ```bash
   export AWS_REGION=us-east-1
   export CLUSTER=test-terraform-cluster   # must match your Terraform
   export ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
   export DOMAIN=samuelnartey.cloud           # use a domain you own
   ```

In the YAML files below, replace `samuelnartey.cloud` and `<GITHUB_USER>` with your own values.

---

## Step 1: Create the Terraform remote backend

**Why:** A **remote state backend** keeps Terraform's record of your infrastructure safe, encrypted, versioned and **locked** so two runs cannot corrupt it.

**How:**

```bash
export TF_BUCKET=devopsdock-tfstate-$ACCOUNT_ID

aws s3api create-bucket --bucket $TF_BUCKET --region us-east-1
aws s3api put-bucket-versioning --bucket $TF_BUCKET \
  --versioning-configuration Status=Enabled
```

New buckets are encrypted and block public access by default. Add this to `terraform/terraform.tf` (merge it into the existing `terraform` block):

```hcl
terraform {
  required_version = ">= 1.11"

  backend "s3" {
    bucket       = "devopsdock-tfstate-<ACCOUNT_ID>"
    key          = "eks/terraform.tfstate"
    region       = "us-east-1"
    encrypt      = true
    use_lockfile = true   # DynamoDB locking is deprecated
  }
}
```

---
# NB: This step is only appliicable to the 0ld c0nfig was practising with during the bashion config but the new eks.tf has the eks accss entry already created,you can check.

## Step 2: Provision the network, cluster and bastion

**Why:** **Infrastructure as Code (IaC)** builds the VPC, EKS cluster and admin host the same way every time.

**How:**

1. Check these settings in the `terraform/` files before applying:
   - Kubernetes version is `1.36`.
   - The EKS **authentication mode** allows access entries (`API` or `API_AND_CONFIG_MAP`).
   - The API server endpoint is **private** (public access disabled).
   - Worker nodes are in private subnets, with enough memory (for example 3 x `t3.large`).
2. Give the bastion an IAM role for **SSM Session Manager** (shell access with no open SSH port and no key files). If your Terraform does not already do this, add:

   ```hcl
   resource "aws_iam_role" "bastion" {
     name = "eks-bastion-role"
     assume_role_policy = jsonencode({
       Version   = "2012-10-17"
       Statement = [{ Effect = "Allow", Action = "sts:AssumeRole",
                      Principal = { Service = "ec2.amazonaws.com" } }]
     })
   }

   resource "aws_iam_role_policy_attachment" "bastion_ssm" {
     role       = aws_iam_role.bastion.name
     policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
   }

   resource "aws_iam_role_policy" "bastion_eks" {
     role = aws_iam_role.bastion.id
     policy = jsonencode({
       Version   = "2012-10-17"
       Statement = [{ Effect = "Allow", Action = "eks:DescribeCluster", Resource = "*" }]
     })
   }

   resource "aws_iam_instance_profile" "bastion" {
     name = "eks-bastion-profile"
     role = aws_iam_role.bastion.name
   }
   ```

   Set `iam_instance_profile = aws_iam_instance_profile.bastion.name` on the bastion instance. Also allow HTTPS (443) from the bastion's security group to the EKS cluster security group.

3. Apply:

   ```bash
   cd terraform
   terraform init
   terraform plan
   terraform apply
   ```
# NB: This step is only appliicable to the 0ld c0nfig was practising with during the bashion config but the new eks.tf has the eks accss entry already created,you can check.

4. Give the bastion permission inside Kubernetes using an **EKS access entry** (the current replacement for editing the `aws-auth` ConfigMap):

   ```bash
   aws eks create-access-entry --cluster-name $CLUSTER \
     --principal-arn arn:aws:iam::$ACCOUNT_ID:role/eks-bastion-role

   aws eks associate-access-policy --cluster-name $CLUSTER \
     --principal-arn arn:aws:iam::$ACCOUNT_ID:role/eks-bastion-role \
     --policy-arn arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy \
     --access-scope type=cluster
   ```

   Cluster admin is fine for a lab. Narrow it in real environments.

---

## Step 3: Connect to the bastion

**Why:** With a private API endpoint, `kubectl` only works from inside the **VPC** (your private AWS network).

**How:**

```bash
aws ssm start-session --target <bastion-instance-id>
sudo su - ubuntu
```
Error? laptop might be missing the **Session Manager plugin**, which the AWS CLI needs to open a session. Install it in this Ubuntu terminal:

```bash
curl "https://s3.amazonaws.com/session-manager-downloads/plugin/latest/ubuntu_64bit/session-manager-plugin.deb" -o /tmp/session-manager-plugin.deb
dpkg -i /tmp/session-manager-plugin.deb
```

Then connect again:

```bash
aws ssm start-session --target i-0f6641fd413501e3a --region us-east-1
```

Or skip the install and use the console: **EC2 → Instances → bastion-host → Connect → Session Manager → Connect**.

Once you're in, run `bash`, then `cd ~`, and continue with the `aws-cli` and `kubectl` install commands.
On the bastion, install [AWS CLI v2](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html), [kubectl](https://docs.aws.amazon.com/eks/latest/userguide/install-kubectl.html), [Helm](https://helm.sh/docs/intro/install/) and Git. Do **not** run `aws configure` there, because the instance role supplies credentials.


These steps follow the current AWS and Helm docs for your x86 Ubuntu bastion. Run one block at a time.

Run one block at a time.

## Getting started

```bash
bash
cd ~
sudo apt-get update
```

## 1. Git

Installed from Ubuntu's own repository, along with the tools needed later.

```bash
sudo apt-get install -y git unzip curl gpg apt-transport-https
git --version
```

## 2. AWS CLI v2

Uses AWS's command line installer.

```bash
curl "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o "awscliv2.zip"
unzip -q awscliv2.zip
sudo ./aws/install
aws --version
```

## 3. kubectl 1.34

Uses the Amazon EKS build. First download the binary and verify it:

```bash
curl -O https://s3.us-west-2.amazonaws.com/amazon-eks/1.34.9/2026-07-05/bin/linux/amd64/kubectl
curl -O https://s3.us-west-2.amazonaws.com/amazon-eks/1.34.9/2026-07-05/bin/linux/amd64/kubectl.sha256
sha256sum -c kubectl.sha256
```

Continue only if the output says `kubectl: OK`.

```bash
sudo install -m 0755 kubectl /usr/local/bin/kubectl
kubectl version --client
```

## 4. Helm

Uses the apt method from Helm's docs (the package is community maintained).

```bash
curl -fsSL https://packages.buildkite.com/helm-linux/helm-debian/gpgkey | gpg --dearmor | sudo tee /usr/share/keyrings/helm.gpg > /dev/null
echo "deb [signed-by=/usr/share/keyrings/helm.gpg] https://packages.buildkite.com/helm-linux/helm-debian/any/ any main" | sudo tee /etc/apt/sources.list.d/helm-stable-debian.list
sudo apt-get update
sudo apt-get install -y helm
helm version
```

## 5. Connect to the cluster

```bash
aws sts get-caller-identity
aws eks update-kubeconfig --region us-east-1 --name terraform-cluster
kubectl get nodes
```

The identity should show `bastion-ssm-role`, and the nodes should be `Ready`.

## Troubleshooting

| Problem | Cause | Fix |
|---|---|---|
| `unzip: cannot find or open awscliv2.zip` | The filename picked up a line break while pasting | `mv awscliv2.zip* awscliv2.zip` |
| `sudo: ./aws/install: command not found` | You are inside the `aws` folder | `cd ~`, then run the command again |
| Two copies of a tool | It was also installed with snap | `sudo snap remove <name>` |

## References

- [AWS CLI install guide](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html)
- [Amazon EKS: install kubectl](https://docs.aws.amazon.com/eks/latest/userguide/install-kubectl.html)
- [Helm install guide](https://helm.sh/docs/intro/install/)

Clone your fork, set the Step 0 variables, then:

```bash
aws eks update-kubeconfig --region $AWS_REGION --name $CLUSTER
kubectl get nodes
```

**Checkpoint:** every node shows `Ready`.

> From here, **[Laptop]** means run on your laptop and **[Bastion]** means run on the bastion.

---

## Step 4: Set up pod permissions and EKS add-ons [Laptop]

**Why:** **EKS Pod Identity** gives each pod only the AWS permissions it needs, without storing keys in the cluster.

**How:**

1. Install the Pod Identity Agent (skip if Terraform already did):

   ```bash
   aws eks create-addon --cluster-name $CLUSTER --addon-name eks-pod-identity-agent
   ```

2. Create a reusable trust policy:

   ```bash
   cat > trust.json <<'EOF'
   {
     "Version": "2012-10-17",
     "Statement": [{
       "Effect": "Allow",
       "Principal": { "Service": "pods.eks.amazonaws.com" },
       "Action": ["sts:AssumeRole", "sts:TagSession"]
     }]
   }
   EOF
   ```

3. **Load Balancer Controller role** (lets Kubernetes create AWS load balancers):

   ```bash
   curl -o iam_policy.json https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/v3.6.3/docs/install/iam_policy.json

   aws iam create-policy --policy-name AWSLoadBalancerControllerIAMPolicy \
     --policy-document file://iam_policy.json

   aws iam create-role --role-name AmazonEKSLoadBalancerControllerRole \
     --assume-role-policy-document file://trust.json
   aws iam attach-role-policy --role-name AmazonEKSLoadBalancerControllerRole \
     --policy-arn arn:aws:iam::$ACCOUNT_ID:policy/AWSLoadBalancerControllerIAMPolicy

   aws eks create-pod-identity-association --cluster-name $CLUSTER \
     --namespace kube-system --service-account aws-load-balancer-controller \
     --role-arn arn:aws:iam::$ACCOUNT_ID:role/AmazonEKSLoadBalancerControllerRole
   ```

4. **EBS CSI driver** (creates disks for databases such as Elasticsearch):

   ```bash
   aws iam create-role --role-name EbsCsiPodRole \
     --assume-role-policy-document file://trust.json
   aws iam attach-role-policy --role-name EbsCsiPodRole \
     --policy-arn arn:aws:iam::aws:policy/AmazonEBSCSIDriverPolicyV2

   aws eks create-addon --cluster-name $CLUSTER --addon-name aws-ebs-csi-driver \
     --pod-identity-associations serviceAccount=ebs-csi-controller-sa,roleArn=arn:aws:iam::$ACCOUNT_ID:role/EbsCsiPodRole
   ```

5. **Metrics Server** (supplies the CPU figures used for autoscaling):

   ```bash
   aws eks create-addon --cluster-name $CLUSTER --addon-name metrics-server
   ```

**Checkpoint:** `aws eks list-addons --cluster-name $CLUSTER` lists all the add-ons.

---

## Step 5: Set up DNS and HTTPS certificate [Laptop]

**Why:** **Route 53** turns your domain name into an address, and **ACM** provides a free TLS certificate for HTTPS.

**How:**

1. If you do not already have a public hosted zone, create one and copy its four name servers to your domain registrar:

   ```bash
   aws route53 create-hosted-zone --name $DOMAIN --caller-reference $(date +%s)
   ```

2. In the **ACM console** (same Region as the cluster), request a public certificate for `*.samuelnartey.cloud`.
3. Choose **DNS validation**, then **Create records in Route 53**.
4. Wait for the status **Issued** and copy the certificate ARN.

---

## Step 6: Install Gateway API and the Load Balancer Controller [Bastion]

**Why:** **Gateway API** is the newer Kubernetes standard for routing outside traffic, and the controller turns it into a real **Application Load Balancer (ALB)**.

**How:**

1. Install the standard Gateway API **CRDs** (Custom Resource Definitions, which teach Kubernetes new object types):

   ```bash
   kubectl apply --server-side=true -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.6.0/standard-install.yaml
   ```

2. Install the controller. The chart also installs the AWS-specific CRDs:

   ```bash
   export VPC_ID=$(aws eks describe-cluster --name $CLUSTER \
     --query cluster.resourcesVpcConfig.vpcId --output text)

   helm repo add eks https://aws.github.io/eks-charts
   helm repo update eks
   helm install aws-load-balancer-controller eks/aws-load-balancer-controller \
     -n kube-system --version 3.6.3 \
     --set clusterName=$CLUSTER --set region=$AWS_REGION --set vpcId=$VPC_ID \
     --set serviceAccount.create=true \
     --set serviceAccount.name=aws-load-balancer-controller
   ```

3. Create `gateway-api-manifests/gateway.yaml`:

   ```yaml
   apiVersion: gateway.networking.k8s.io/v1
   kind: GatewayClass
   metadata:
     name: aws-alb-gateway-class
   spec:
     controllerName: gateway.k8s.aws/alb
   ---
   apiVersion: gateway.k8s.aws/v1
   kind: LoadBalancerConfiguration
   metadata:
     name: app-gw-lbconfig
     namespace: default
   spec:
     scheme: internet-facing
     # sourceRanges: ["<YOUR_PUBLIC_IP>/32"]   # recommended for a lab
     listenerConfigurations:
       - protocolPort: HTTPS:443
         defaultCertificate: <CERTIFICATE_ARN>
   ---
   apiVersion: gateway.networking.k8s.io/v1
   kind: Gateway
   metadata:
     name: app-alb-gateway
     namespace: default
   spec:
     gatewayClassName: aws-alb-gateway-class
     infrastructure:
       parametersRef:
         group: gateway.k8s.aws
         kind: LoadBalancerConfiguration
         name: app-gw-lbconfig
     listeners:
       - name: http
         protocol: HTTP
         port: 80
         hostname: "*.samuelnartey.cloud"
         allowedRoutes: { namespaces: { from: All } }
       - name: https
         protocol: HTTPS
         port: 443
         hostname: "*.samuelnartey.cloud"
         allowedRoutes: { namespaces: { from: All } }
   ---
   # Send all HTTP visitors to HTTPS
   apiVersion: gateway.networking.k8s.io/v1
   kind: HTTPRoute
   metadata:
     name: https-redirect
     namespace: default
   spec:
     parentRefs:
       - name: app-alb-gateway
         sectionName: http
     rules:
       - filters:
           - type: RequestRedirect
             requestRedirect: { scheme: https, statusCode: 301 }
   ```

4. Apply and verify:

   ```bash
   kubectl apply -f gateway-api-manifests/gateway.yaml
   kubectl get deployment -n kube-system aws-load-balancer-controller
   kubectl get gateway
   ```

**Checkpoint:** the controller is `2/2` and the gateway shows `PROGRAMMED: True` (allow a few minutes).

---

## Step 7: Install ExternalDNS [Laptop]

**Why:** **ExternalDNS** creates Route 53 records automatically from your Kubernetes routes.

**How:**

```bash
ZONE_ID=$(aws route53 list-hosted-zones-by-name --dns-name $DOMAIN \
  --query 'HostedZones[0].Id' --output text | cut -d/ -f3)

cat > dns-policy.json <<EOF
{ "Version": "2012-10-17", "Statement": [
  { "Effect": "Allow",
    "Action": ["route53:ChangeResourceRecordSets","route53:ListResourceRecordSets","route53:ListTagsForResources"],
    "Resource": "arn:aws:route53:::hostedzone/$ZONE_ID" },
  { "Effect": "Allow", "Action": "route53:ListHostedZones", "Resource": "*" }
]}
EOF

aws iam create-policy --policy-name AllowExternalDNSUpdates \
  --policy-document file://dns-policy.json
aws iam create-role --role-name ExternalDnsPodRole \
  --assume-role-policy-document file://trust.json
aws iam attach-role-policy --role-name ExternalDnsPodRole \
  --policy-arn arn:aws:iam::$ACCOUNT_ID:policy/AllowExternalDNSUpdates

aws eks create-addon --cluster-name $CLUSTER --addon-name external-dns \
  --pod-identity-associations serviceAccount=external-dns,roleArn=arn:aws:iam::$ACCOUNT_ID:role/ExternalDnsPodRole \
  --configuration-values "{\"sources\":[\"gateway-httproute\"],\"domainFilters\":[\"$DOMAIN\"]}"
```

If AWS rejects the configuration values, list the accepted fields with `aws eks describe-addon-configuration` (give it the add-on name and version).

---

## Step 8: Build images with GitHub Actions (CI) [Laptop]

**Why:** **Continuous Integration (CI)** automatically builds, security-scans and publishes a container image whenever code changes.

**How:**

1. Create `.github/workflows/microservice-ci.yaml` (replace the existing file):

   ```yaml
   name: Microservice CI

   on:
     workflow_call:
       inputs:
         service:
           required: true
           type: string

   jobs:
     build:
       runs-on: ubuntu-latest
       steps:
         - uses: actions/checkout@v4
         - uses: docker/setup-buildx-action@v3
         - uses: docker/login-action@v3
           with:
             registry: ghcr.io
             username: ${{ github.actor }}
             password: ${{ secrets.GITHUB_TOKEN }}

         - name: Set image name and build folder
           env:
             SERVICE: ${{ inputs.service }}
           run: |
             OWNER=$(echo "$GITHUB_REPOSITORY_OWNER" | tr '[:upper:]' '[:lower:]')
             echo "IMAGE=ghcr.io/$OWNER/microservices-demo/$SERVICE:sha-$GITHUB_SHA" >> "$GITHUB_ENV"
             DIR="src/$SERVICE"
             if [ "$SERVICE" = "cartservice" ]; then DIR="src/cartservice/src"; fi
             echo "DIR=$DIR" >> "$GITHUB_ENV"

         - name: Build image
           uses: docker/build-push-action@v6
           with:
             context: ${{ env.DIR }}
             load: true
             tags: ${{ env.IMAGE }}
             cache-from: type=gha,scope=${{ inputs.service }}
             cache-to: type=gha,mode=max,scope=${{ inputs.service }}

         - name: Scan image with Trivy
           uses: aquasecurity/trivy-action@57a97c7e7821a5776cebc9bb87c984fa69cba8f1 # v0.35.0
           with:
             image-ref: ${{ env.IMAGE }}
             severity: HIGH,CRITICAL
             exit-code: "0"   # set to "1" to block vulnerable images

         - name: Push image
           run: docker push "$IMAGE"
   ```

2. Create `.github/workflows/ci-trigger.yaml`:

   ```yaml
   name: Microservices Trigger CI

   on:
     push:
       branches: [main]
       paths: ["src/**"]
     workflow_dispatch:   # manual run that builds everything

   permissions:
     contents: read
     packages: write

   jobs:
     detect-changes:
       runs-on: ubuntu-latest
       outputs:
         services: ${{ steps.changed.outputs.services }}
       steps:
         - uses: actions/checkout@v4
           with:
             fetch-depth: 0
         - id: changed
           env:
             BEFORE: ${{ github.event.before }}
           run: |
             ALL="adservice cartservice checkoutservice currencyservice emailservice frontend loadgenerator paymentservice productcatalogservice recommendationservice shippingservice"
             if [ "$GITHUB_EVENT_NAME" = "workflow_dispatch" ]; then
               LIST="$ALL"
             else
               LIST=""
               for s in $ALL; do
                 git diff --quiet "$BEFORE" "$GITHUB_SHA" -- "src/$s" || LIST="$LIST $s"
               done
             fi
             echo "services=$(echo $LIST | jq -R -c 'split(" ") | map(select(length > 0))')" >> "$GITHUB_OUTPUT"

     build-and-push:
       needs: detect-changes
       if: needs.detect-changes.outputs.services != '[]'
       strategy:
         fail-fast: false
         matrix:
           service: ${{ fromJson(needs.detect-changes.outputs.services) }}
       uses: ./.github/workflows/microservice-ci.yaml
       with:
         service: ${{ matrix.service }}
   ```

3. Commit and push. In GitHub, open **Actions**, enable workflows on your fork, then run **Microservices Trigger CI** manually.
4. In each package's settings: make it **Public** (so EKS can pull it) and confirm your repository has **Write** access.

**Checkpoint:** 11 images appear under your GitHub **Packages**. Note the `sha-...` tag.

> **Security note:** tags can be moved by attackers. Pin every third-party action to a full commit SHA in real projects.

---

## Step 9: Prepare the app configuration [Laptop]
### Run these in order
---
## Helm Chart and Kustomize Routing

**Why:** Helm templates the application, and Kustomize adds your networking files on top without editing the templates.

**How:**

### 1. Prepare the Helm chart

#### 1.1 Get the chart files from the original repo

Run these in order:

```bash
cd ~/microservice_project
git clone --depth 1 https://github.com/onartey/my-test-app.git original-repo
ls original-repo/helm-chart
```

You should see `Chart.yaml`, `README.md`, `templates` and `values.yaml`.

Copy only what you are missing:

```bash
cp -r original-repo/helm-chart/templates test-repo/helm-chart/
cp original-repo/helm-chart/Chart.yaml test-repo/helm-chart/
```

> **Note:** Make sure `kustomization.yaml`, the `templates` folder and `Chart.yaml` are all in place, otherwise you will run into issues. (Check Samuel's folders for those details.)

#### 1.2 Edit `helm-chart/values.yaml`

Update these existing keys. The full file is shown below; the only addition at the end is `shoppingAssistantService`.

```yaml
# Copyright 2024 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     https://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Default values for onlineboutique.
# This is a YAML-formatted file.
# Declare variables to be passed into your templates.

images:
  adservice:
    repository: ghcr.io/onartey/microservices-demo/adservice
    # Overrides the image tag whose default is the chart appVersion.
    tag: sha-ec1be7ec97b16698615568775509c30232e9268e
  cartservice:
    repository: ghcr.io/onartey/microservices-demo/cartservice
    tag: sha-ec1be7ec97b16698615568775509c30232e9268e
  checkoutservice:
    repository: ghcr.io/onartey/microservices-demo/checkoutservice
    tag: sha-ec1be7ec97b16698615568775509c30232e9268e
  currencyservice:
    repository: ghcr.io/onartey/microservices-demo/currencyservice
    tag: sha-ec1be7ec97b16698615568775509c30232e9268e
  emailservice:
    repository: ghcr.io/onartey/microservices-demo/emailservice
    tag: sha-ec1be7ec97b16698615568775509c30232e9268e
  frontend:
    repository: ghcr.io/onartey/microservices-demo/frontend
    tag: sha-ec1be7ec97b16698615568775509c30232e9268e
  loadgenerator:
    repository: ghcr.io/onartey/microservices-demo/loadgenerator
    tag: sha-ec1be7ec97b16698615568775509c30232e9268e
  paymentservice:
    repository: ghcr.io/onartey/microservices-demo/paymentservice
    tag: sha-ec1be7ec97b16698615568775509c30232e9268e
  productcatalogservice:
    repository: ghcr.io/onartey/microservices-demo/productcatalogservice
    tag: sha-ec1be7ec97b16698615568775509c30232e9268e
  recommendationservice:
    repository: ghcr.io/onartey/microservices-demo/recommendationservice
    tag: sha-ec1be7ec97b16698615568775509c30232e9268e
  shippingservice:
    repository: ghcr.io/onartey/microservices-demo/shippingservice
    tag: sha-ec1be7ec97b16698615568775509c30232e9268e

serviceAccounts:
  # Specifies whether service accounts should be created.
  create: true
  # Annotations to add to the service accounts.
  annotations: {}
  # Annotations to add only for the cartservice app. This allows to follow the least privilege principle
  # where only cartservice needs to connect to external database for example via Workload Identity.
  annotationsOnlyForCartservice: false

networkPolicies:
  # Specifies if the NetworkPolicies are created or not. If true, one fine granular NetworkPolicy per app is created.
  create: false

sidecars:
  # Specifies if the Sidecars are created or not. If true, one fine granular Sidecar per app is created.
  create: false

authorizationPolicies:
  # Specifies if the AuthorizationPolicies are created or not. If true, one fine granular AuthorizationPolicy per app is created.
  create: false

opentelemetryCollector:
  create: false
  name: opentelemetrycollector
  # Specifies the project id for the otel collector. If set as "PROJECT_ID" (default value),
  # an initContainer will automatically retrieve the project id value from the metadata server.
  projectId: "PROJECT_ID"

googleCloudOperations:
  profiler: false
  tracing: false
  metrics: false

seccompProfile:
  enable: false
  type: RuntimeDefault

securityContext:
  enable: true

adService:
  create: true
  name: adservice
  resources:
    requests:
      cpu: 200m
      memory: 180Mi
    limits:
      cpu: 300m
      memory: 300Mi

cartService:
  create: true
  name: cartservice
  resources:
    requests:
      cpu: 200m
      memory: 128Mi
    limits:
      cpu: 300m
      memory: 256Mi

checkoutService:
  create: true
  name: checkoutservice
  resources:
    requests:
      cpu: 100m
      memory: 64Mi
    limits:
      cpu: 200m
      memory: 128Mi

currencyService:
  create: true
  name: currencyservice
  resources:
    requests:
      cpu: 100m
      memory: 128Mi
    limits:
      cpu: 200m
      memory: 256Mi

emailService:
  create: true
  name: emailservice
  resources:
    requests:
      cpu: 100m
      memory: 64Mi
    limits:
      cpu: 200m
      memory: 128Mi

frontend:
  create: true
  name: frontend
  externalService: false
  cymbalBranding: false
  # One of: local, gcp, aws, azure, onprem, alibaba.
  # When not set, defaults to "local" unless running in GKE, otherwise auto-sets to gcp.
  platform: aws
  singleSharedSession: false
  virtualService:
    create: false
    hosts:
      - "*"
    gateway:
      name: asm-ingressgateway
      namespace: asm-ingress
      labelKey: asm
      labelValue: ingressgateway
  resources:
    requests:
      cpu: 100m
      memory: 64Mi
    limits:
      cpu: 200m
      memory: 128Mi

loadGenerator:
  create: true
  name: loadgenerator
  checkFrontendInitContainer: true
  resources:
    requests:
      cpu: 300m
      memory: 256Mi
    limits:
      cpu: 500m
      memory: 512Mi

paymentService:
  create: true
  name: paymentservice
  resources:
    requests:
      cpu: 100m
      memory: 128Mi
    limits:
      cpu: 200m
      memory: 256Mi

productCatalogService:
  create: true
  name: productcatalogservice
  # Specifies an extra latency to any request on productcatalogservice, by default no extra latency.
  extraLatency: ""
  resources:
    requests:
      cpu: 100m
      memory: 64Mi
    limits:
      cpu: 200m
      memory: 128Mi

recommendationService:
  create: true
  name: recommendationservice
  resources:
    requests:
      cpu: 100m
      memory: 220Mi
    limits:
      cpu: 200m
      memory: 450Mi

shippingService:
  create: true
  name: shippingservice
  resources:
    requests:
      cpu: 100m
      memory: 64Mi
    limits:
      cpu: 200m
      memory: 128Mi

cartDatabase:
  # Specifies the type of the cartservice's database, could be either redis or spanner.
  type: redis
  connectionString: "redis-cart:6379"
  inClusterRedis:
    create: true
    name: redis-cart
    # Uses the public redis image from Docker Hub, otherwise will use the images.repository.
    publicRepository: true
  externalRedisTlsOrigination:
    enable: false
    name: exernal-redis-tls-origination
    endpointAddress: ""
    endpointPort: ""
    certificate: ""

# @TODO: This service is not currently available in Helm.
# https://github.com/GoogleCloudPlatform/microservices-demo/tree/main/kustomize/components/shopping-assistant
shoppingAssistantService:
  create: false
  name: shoppingassistantservice
```

### 2. Create the routing manifest

Create `microservices-extra-kube-manifests/routing.yaml`:

```yaml
apiVersion: gateway.k8s.aws/v1
kind: TargetGroupConfiguration   # tells the ALB to send traffic to pod IPs
metadata:
  name: app-tg-config
  namespace: boutique-app
spec:
  targetReference:
    name: frontend
  defaultConfiguration:
    targetType: ip
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute                  # maps a hostname to a Service
metadata:
  name: app-route
  namespace: boutique-app
spec:
  hostnames: ["app.samuelnartey.cloud"]
  parentRefs:
    - name: app-alb-gateway
      namespace: default
      sectionName: https
  rules:
    - backendRefs:
        - name: frontend
          port: 80
```
<!-- 2. Create `microservices-extra-kube-manifests/routing.yaml`:

   ```yaml
   apiVersion: gateway.k8s.aws/v1
   kind: TargetGroupConfiguration   # tells the ALB to send traffic to pod IPs
   metadata:
     name: app-tg-config
     namespace: boutique-app
   spec:
     targetReference:
       name: frontend
     defaultConfiguration:
       targetType: ip
   ---
   apiVersion: gateway.networking.k8s.io/v1
   kind: HTTPRoute                  # maps a hostname to a Service
   metadata:
     name: app-route
     namespace: boutique-app
   spec:
     hostnames: ["app.samuelnartey.cloud"]
     parentRefs:
       - name: app-alb-gateway
         namespace: default
         sectionName: https
     rules:
       - backendRefs:
           - name: frontend
             port: 80
   ``` -->

3. Replace the root `kustomization.yaml`:

   ```yaml
   apiVersion: kustomize.config.k8s.io/v1beta1
   kind: Kustomization

   resources:
     - microservices-extra-kube-manifests/routing.yaml

   helmGlobals:
     chartHome: .        # use the chart stored in this repository

   helmCharts:
     - name: helm-chart
       releaseName: boutique-app
       namespace: boutique-app
       valuesFile: helm-chart/values.yaml
   ```

4. Test it if you have Kustomize installed, then commit and push:

   ```bash
   kustomize build --enable-helm . | grep "image:"
   ```
   kustomize build --enable-helm . | grep "image:"

if you get any error related to kustomiz or helm nstall them below and run the command again
## Prerequisite: Helm

Kustomize needs the `helm` program to render charts listed under `helmCharts` in `kustomization.yaml`. If you see an error like `helm: executable file not found in $PATH`, install Helm:

```bash
curl https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash
```

Verify the installation:

```bash
helm version
```

If `helm version` prints a version number, the install worked.

If the install fails with a permissions error, run it with `sudo`:

```bash
curl https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | sudo bash
```
Every line should show ghcr.io/onartey/microservices-demo/... with your sha-ec1be7e... tag.


---

## Step 10: Install Argo CD and deploy (CD) [Bastion]

**Why:** **Argo CD** implements **GitOps**: Git is the single source of truth, and the cluster is continuously synced to match it.

**How:**


'''
1. Create `argocd/values.yaml`:

   ```yaml
   configs:
     params:
       server.insecure: true   # TLS ends at the ALB
     cm:
       kustomize.buildOptions: "--enable-helm"
   server:
     httproute:
       enabled: true
       parentRefs:
         - name: app-alb-gateway
           namespace: default
           sectionName: https
       hostnames: ["argocd.samuelnartey.cloud"]
       rules:
         - matches:
             - path: { type: PathPrefix, value: / }
   ```

2. Create `argocd/target-grp.yaml`:

   ```yaml
   apiVersion: gateway.k8s.aws/v1
   kind: TargetGroupConfiguration
   metadata:
     name: argo-tg-config
     namespace: argocd
   spec:
     targetReference:
       name: argo-cd-argocd-server
     defaultConfiguration:
       targetType: ip
       healthCheckConfig:
         healthCheckPath: /healthz
   ```

3. Create `argocd/argocd-apps/boutique-app.yaml`:

   ```yaml
   apiVersion: argoproj.io/v1alpha1
   kind: Application
   metadata:
     name: boutique-app
     namespace: argocd
   spec:
     project: default
     source:
       repoURL: https://github.com/<GITHUB_USER>/Production-Grade_GitOps-Driven_Microservices-Demo.git
       targetRevision: main
       path: .
     destination:
       server: https://kubernetes.default.svc
       namespace: boutique-app
     syncPolicy:
       automated: { prune: true, selfHeal: true }
       syncOptions: ["CreateNamespace=true"]
   ```

4. Push these files, run `git pull` on the bastion, then:
## Install Argo CD and Deploy the App (CD) `[Bastion]`

**Why:** Argo CD implements GitOps. Git is the single source of truth, and the cluster is continuously synced to match it.

**Flow:** `Git repo` → `Argo CD` → `Kubernetes cluster` → `ALB` → `your app`

---

### Step 1: Push the files and pull them on the bastion

1. On your local machine, push the new `argocd/` files to GitHub:

```bash
git add argocd/
git commit -m "Add Argo CD config"
git push origin main
```

2. On the **bastion**, download them:

```bash
git pull   # Bastion is the machine that talks to the cluster, so it needs its own copy of the files
```

---

### Step 2: Install Argo CD

```bash
helm repo add argo https://argoproj.github.io/argo-helm   # Tell Helm where the Argo CD chart lives
helm repo update argo                                      # Refresh the chart list to get the latest info
```

```bash
helm install argo-cd argo/argo-cd -n argocd --create-namespace \
  --version 9.4.0 -f argocd/values.yaml
```

| Part | Meaning |
|---|---|
| `helm install argo-cd` | Install a release and name it `argo-cd` (this is why the Service is called `argo-cd-argocd-server`) |
| `argo/argo-cd` | The chart to install, from the `argo` repo added above |
| `-n argocd` | Install into the `argocd` namespace |
| `--create-namespace` | Create the namespace if it does not exist yet |
| `--version 9.4.0` | Pin the chart version so the install is repeatable |
| `-f argocd/values.yaml` | Use your settings file to override the defaults |

---

### Step 3: Apply the target group config and the application

```bash
kubectl apply -f argocd/target-grp.yaml                 # Tell the ALB to send traffic straight to Argo CD's pod IPs
kubectl apply -f argocd/argocd-apps/boutique-app.yaml   # Tell Argo CD: "watch my Git repo and deploy it"
```

> **Order matters.** Install Argo CD first. The `Application` resource type only exists once Argo CD is running.

---

### Step 4: Get the first admin password

Username: `admin`

```bash
kubectl -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath="{.data.password}" | base64 -d; echo
```

| Part | Meaning |
|---|---|
| `argocd-initial-admin-secret` | Secret where Argo CD stored a random password at install time |
| `jsonpath="{.data.password}"` | Pick out only the password field |
| `base64 -d` | Secrets are stored base64-encoded, so decode into readable text |
| `; echo` | Add a new line so the terminal prompt does not stick to the password |

---

### Step 5: Sign in and clean up

1. Open `https://argocd.samuelnartey.cloud` and log in as `admin`.
2. Change the password: **User Info → Update Password**.
3. Delete the initial secret so the old password is not left in the cluster:

```bash
kubectl -n argocd delete secret argocd-initial-admin-secret
```

---

### Checkpoint

| Check | What it means |
|---|---|
| **Synced** | What is in the cluster matches what is in Git |
| **Healthy** | Pods are running and passing their health checks |
| `https://app.samuelnartey.cloud` loads | The full chain works: Git → Argo CD → cluster → ALB → app |

---

### Troubleshooting

| Problem | Likely cause and fix |
|---|---|
| Page does not load | Hostname in `values.yaml` / `routing.yaml` does not match your DNS record or ALB certificate. Use the **same domain everywhere**. |
| Target is unhealthy in the ALB | Check `healthCheckPath: /healthz` in `target-grp.yaml` and that the Service name matches (`kubectl -n argocd get svc`). |
| App stuck on `OutOfSync` or `Unknown` | Argo CD cannot read the repo. If it is private, add credentials under **Settings → Repositories** using a read-only token. |
| `kustomize build` fails inside Argo CD | Confirm `kustomize.buildOptions: "--enable-helm"` is set in `values.yaml`. |
   ```bash
   helm repo add argo https://argoproj.github.io/argo-helm
   helm repo update argo
   helm install argo-cd argo/argo-cd -n argocd --create-namespace \
     --version 9.4.0 -f argocd/values.yaml
   kubectl apply -f argocd/target-grp.yaml
   kubectl apply -f argocd/argocd-apps/boutique-app.yaml
   ```

5. Get the first password (username `admin`):

   ```bash
   kubectl -n argocd get secret argocd-initial-admin-secret \
     -o jsonpath="{.data.password}" | base64 -d; echo
   ```

6. Sign in at `https://argocd.samuelnartey.cloud`, change the password, then delete that initial secret.

**Checkpoint:** the app is **Synced** and **Healthy**, and `https://app.samuelnartey.cloud` loads.

---

## Step 11: Connect CI to CD with Image Updater [Bastion]

**Why:** **Argo CD Image Updater** spots new image tags and commits them to Git, so releases need no manual `kubectl`.

**How:**

1. In GitHub, create a **fine-grained token** for this repository only, with **Contents: Read and write**.
2. Store it as a Kubernetes Secret and install the updater:

   ```bash
   read -s GITHUB_PAT   # paste the token, press Enter

   kubectl -n argocd create secret generic git-creds \
     --from-literal=username=<GITHUB_USER> \
     --from-literal=password="$GITHUB_PAT"

   helm install argocd-image-updater argo/argocd-image-updater \
     -n argocd --version 1.0.5
   ```

3. Create `argocd/image-updater.yaml`:

   ```yaml
   apiVersion: argocd-image-updater.argoproj.io/v1alpha1
   kind: ImageUpdater
   metadata:
     name: boutique-image-updater
     namespace: argocd
   spec:
     commonUpdateSettings:
       updateStrategy: newest-build
       allowTags: "regexp:^sha-[a-f0-9]{40}$"
     applicationRefs:
       - namePattern: "boutique-app"
         writeBackConfig:
           method: "git:secret:argocd/git-creds"
           gitConfig:
             branch: main
             writeBackTarget: kustomization
         images:
           - { alias: adservice, imageName: ghcr.io/<GITHUB_USER>/microservices-demo/adservice }
           - { alias: cartservice, imageName: ghcr.io/<GITHUB_USER>/microservices-demo/cartservice }
           - { alias: checkoutservice, imageName: ghcr.io/<GITHUB_USER>/microservices-demo/checkoutservice }
           - { alias: currencyservice, imageName: ghcr.io/<GITHUB_USER>/microservices-demo/currencyservice }
           - { alias: emailservice, imageName: ghcr.io/<GITHUB_USER>/microservices-demo/emailservice }
           - { alias: frontend, imageName: ghcr.io/<GITHUB_USER>/microservices-demo/frontend }
           - { alias: loadgenerator, imageName: ghcr.io/<GITHUB_USER>/microservices-demo/loadgenerator }
           - { alias: paymentservice, imageName: ghcr.io/<GITHUB_USER>/microservices-demo/paymentservice }
           - { alias: productcatalogservice, imageName: ghcr.io/<GITHUB_USER>/microservices-demo/productcatalogservice }
           - { alias: recommendationservice, imageName: ghcr.io/<GITHUB_USER>/microservices-demo/recommendationservice }
           - { alias: shippingservice, imageName: ghcr.io/<GITHUB_USER>/microservices-demo/shippingservice }
   ```

4. Apply it and watch the logs:

   ```bash
   kubectl apply -f argocd/image-updater.yaml
   kubectl logs -n argocd -l app.kubernetes.io/name=argocd-image-updater -f
   ```

**Checkpoint:** change something in `src/frontend`, push, and watch: Actions builds, a new commit appears in Git, Argo CD rolls out the image.

> Run `git pull` before your next push, because the updater commits to `main`.

---

## Step 12: Monitoring and alerts [Bastion]

**Why:** **Prometheus** collects metrics, **Grafana** graphs them and **Alertmanager** tells you in Slack when something breaks.

We install monitoring and logging with Helm, outside Argo CD, so app deployers cannot quietly change them.

**How:**

1. At [api.slack.com/apps](https://api.slack.com/apps): create an app, enable **Incoming Webhooks**, add one to `#alertmanager` and copy the URL. Never commit this URL.
2. Store it:

   ```bash
   kubectl create namespace monitoring
   read -s SLACK_URL
   kubectl -n monitoring create secret generic alertmanager-slack-webhook \
     --from-literal=slack-webhook-url="$SLACK_URL"
   ```

3. Create `observability/helm-values/monitoring.yaml`:

   ```yaml
   # EKS manages these, so Prometheus cannot scrape them
   kubeControllerManager: { enabled: false }
   kubeScheduler: { enabled: false }
   kubeEtcd: { enabled: false }

   alertmanager:
     alertmanagerSpec:
       secrets: [alertmanager-slack-webhook]
     config:
       global:
         resolve_timeout: 5m
       route:
         group_by: [namespace]
         group_wait: 30s          # collect alerts before the first message
         group_interval: 5m       # wait before sending group updates
         repeat_interval: 12h     # remind while still firing
         receiver: slack
         routes:
           - receiver: "null"
             matchers: ['alertname = "Watchdog"']
       receivers:
         - name: "null"
         - name: slack
           slack_configs:
             - api_url_file: /etc/alertmanager/secrets/alertmanager-slack-webhook/slack-webhook-url
               channel: "#alertmanager"
               send_resolved: true
   ```

4. Create `observability/routes-monitoring.yaml`:

   ```yaml
   apiVersion: gateway.networking.k8s.io/v1
   kind: HTTPRoute
   metadata: { name: grafana-route, namespace: monitoring }
   spec:
     hostnames: ["grafana.samuelnartey.cloud"]
     parentRefs: [{ name: app-alb-gateway, namespace: default, sectionName: https }]
     rules:
       - backendRefs: [{ name: kube-prometheus-stack-grafana, port: 80 }]
   ---
   apiVersion: gateway.k8s.aws/v1
   kind: TargetGroupConfiguration
   metadata: { name: grafana-tg-config, namespace: monitoring }
   spec:
     targetReference: { name: kube-prometheus-stack-grafana }
     defaultConfiguration:
       targetType: ip
       healthCheckConfig: { healthCheckPath: /api/health }
   ---
   apiVersion: gateway.networking.k8s.io/v1
   kind: HTTPRoute
   metadata: { name: prometheus-route, namespace: monitoring }
   spec:
     hostnames: ["prometheus.samuelnartey.cloud"]
     parentRefs: [{ name: app-alb-gateway, namespace: default, sectionName: https }]
     rules:
       - backendRefs: [{ name: kube-prometheus-stack-prometheus, port: 9090 }]
   ---
   apiVersion: gateway.k8s.aws/v1
   kind: TargetGroupConfiguration
   metadata: { name: prometheus-tg-config, namespace: monitoring }
   spec:
     targetReference: { name: kube-prometheus-stack-prometheus }
     defaultConfiguration:
       targetType: ip
       healthCheckConfig: { healthCheckPath: /-/healthy }
   ```

   > **Warning:** Prometheus has no login. Use `sourceRanges` (Step 6) to limit access to your IP, or leave out its route.

5. Install and expose:

   ```bash
   helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
   helm repo update prometheus-community
   helm upgrade -i kube-prometheus-stack prometheus-community/kube-prometheus-stack \
     -n monitoring --version 81.6.3 -f observability/helm-values/monitoring.yaml
   kubectl apply -f observability/routes-monitoring.yaml
   ```

6. Get the Grafana `admin` password:

   ```bash
   kubectl -n monitoring get secret kube-prometheus-stack-grafana \
     -o jsonpath="{.data.admin-password}" | base64 -d; echo
   ```

**Checkpoint:** Grafana dashboards show data and alerts reach Slack.

---

## Step 13: Centralised logging [Bastion]

**Why:** **Filebeat** ships logs from every node, **Elasticsearch** stores and indexes them, and **Kibana** lets you search them.

**How:**

1. Create `observability/storageclass.yaml` (a **StorageClass** tells Kubernetes what kind of disk to create):

   ```yaml
   apiVersion: storage.k8s.io/v1
   kind: StorageClass
   metadata:
     name: ebs-gp3
     annotations:
       storageclass.kubernetes.io/is-default-class: "true"
   provisioner: ebs.csi.aws.com
   parameters:
     type: gp3
     encrypted: "true"
   reclaimPolicy: Delete
   volumeBindingMode: WaitForFirstConsumer
   ```

2. Install the **ECK operator** (software that manages Elastic components for you) and Elasticsearch:

   ```bash
   kubectl apply -f observability/storageclass.yaml
   kubectl create namespace logging
   helm repo add elastic https://helm.elastic.co
   helm repo update elastic
   helm install eck-operator elastic/eck-operator -n logging --version 3.3.0
   helm install eck-elasticsearch elastic/eck-elasticsearch -n logging --version 0.18.0
   kubectl get elasticsearch -n logging   # wait for green
   ```

3. Create `observability/helm-values/filebeat.yaml`. It runs as a **DaemonSet** (one pod per node):

   ```yaml
   version: 9.3.0
   type: filebeat
   elasticsearchRef: { name: eck-elasticsearch, namespace: logging }

   daemonSet:
     podTemplate:
       spec:
         serviceAccount: elastic-beat-filebeat
         automountServiceAccountToken: true
         dnsPolicy: ClusterFirstWithHostNet
         hostNetwork: true
         containers:
           - name: filebeat
             securityContext: { runAsUser: 0 }
             env:
               - name: NODE_NAME
                 valueFrom: { fieldRef: { fieldPath: spec.nodeName } }
             volumeMounts:
               - { name: varlogcontainers, mountPath: /var/log/containers }
               - { name: varlogpods, mountPath: /var/log/pods }
         volumes:
           - { name: varlogcontainers, hostPath: { path: /var/log/containers } }
           - { name: varlogpods, hostPath: { path: /var/log/pods } }

   config:
     filebeat:
       autodiscover:
         providers:
           - type: kubernetes
             node: ${NODE_NAME}
             hints:
               enabled: true
               default_config:
                 type: filestream
                 id: kubernetes-container-logs-${data.kubernetes.container.id}
                 paths: ["/var/log/containers/*${data.kubernetes.container.id}.log"]
                 parsers: [{ container: {} }]
                 prospector.scanner: { fingerprint.enabled: true, symlinks: true }
                 file_identity.fingerprint: {}
     processors:
       - add_cloud_metadata: {}
       - add_host_metadata: {}

   serviceAccount: { name: elastic-beat-filebeat, namespace: logging }
   clusterRole:
     name: elastic-beat-autodiscover
     rules:
       - { apiGroups: [""], resources: [events, pods, namespaces, nodes], verbs: [get, watch, list] }
       - { apiGroups: [apps], resources: [replicasets], verbs: [get, watch, list] }
       - { apiGroups: [batch], resources: [jobs], verbs: [get, watch, list] }
   clusterRoleBinding:
     name: elastic-beat-autodiscover-binding
     subjects:
       - { kind: ServiceAccount, name: elastic-beat-filebeat, namespace: logging }
     roleRef: { kind: ClusterRole, name: elastic-beat-autodiscover, apiGroup: rbac.authorization.k8s.io }
   ```

4. Install Filebeat and Kibana:

   ```bash
   helm install eck-beats elastic/eck-beats -n logging --version 0.18.0 \
     -f observability/helm-values/filebeat.yaml
   helm install eck-kibana elastic/eck-kibana -n logging --version 0.18.0 \
     --set elasticsearchRef.name=eck-elasticsearch
   ```

5. Create `observability/routes-kibana.yaml` and apply it:

   ```yaml
   apiVersion: gateway.networking.k8s.io/v1
   kind: HTTPRoute
   metadata: { name: kibana-route, namespace: logging }
   spec:
     hostnames: ["kibana.samuelnartey.cloud"]
     parentRefs: [{ name: app-alb-gateway, namespace: default, sectionName: https }]
     rules:
       - backendRefs: [{ name: eck-kibana-kb-http, port: 5601 }]
   ---
   apiVersion: gateway.k8s.aws/v1
   kind: TargetGroupConfiguration
   metadata: { name: kibana-tg-config, namespace: logging }
   spec:
     targetReference: { name: eck-kibana-kb-http }
     defaultConfiguration:
       targetType: ip
       protocol: HTTPS            # ECK serves Kibana over TLS
       healthCheckConfig:
         healthCheckProtocol: HTTPS
         healthCheckPath: /login
   ```

   ```bash
   kubectl apply -f observability/routes-kibana.yaml
   ```

6. Get the `elastic` user's password:

   ```bash
   kubectl -n logging get secret eck-elasticsearch-es-elastic-user \
     -o go-template='{{.data.elastic | base64decode}}'; echo
   ```

**Checkpoint:** in Kibana **Discover** (create a `filebeat-*` data view if asked), filter `kubernetes.namespace : "boutique-app"`.

---

## Step 14: Autoscaling

**Why:** A **Horizontal Pod Autoscaler (HPA)** adds pods when CPU load rises and removes them when it falls.

**How:**

1. **[Laptop]** Create `microservices-extra-kube-manifests/frontend-hpa.yaml`:

   ```yaml
   apiVersion: autoscaling/v2
   kind: HorizontalPodAutoscaler
   metadata:
     name: frontend-hpa
     namespace: boutique-app
   spec:
     scaleTargetRef:
       apiVersion: apps/v1
       kind: Deployment
       name: frontend
     minReplicas: 1
     maxReplicas: 6
     metrics:
       - type: Resource
         resource:
           name: cpu
           target: { type: Utilization, averageUtilization: 50 }
   ```

2. Add it under `resources:` in `kustomization.yaml`, then commit and push. Do not use `kubectl edit`, because Argo CD will revert it.
3. **[Bastion]** Watch:

   ```bash
   kubectl top pods -n boutique-app
   kubectl get hpa -n boutique-app -w
   ```

To force scaling for a quick demo, set the target to `5` in Git, then change it back. Repeat the file for `cartservice`, `checkoutservice` and `recommendationservice`.

---

## Step 15: Cleanup

**Why:** Deleting resources in the right order stops surprise charges and orphaned load balancers.

**How:**

1. **[Bastion]** Remove workloads while the controllers are still running:

   ```bash
   kubectl delete imageupdater --all -n argocd
   kubectl delete application boutique-app -n argocd
   kubectl delete namespace boutique-app
   helm uninstall eck-kibana eck-beats eck-elasticsearch -n logging
   kubectl delete pvc --all -n logging
   helm uninstall kube-prometheus-stack -n monitoring
   helm uninstall argo-cd -n argocd
   kubectl delete httproute --all -A
   kubectl delete gateway app-alb-gateway -n default
   ```

2. Confirm in the EC2 console that the load balancer, target groups and extra EBS volumes are gone.
3. **[Laptop]** `cd terraform && terraform destroy` (read the plan before typing `yes`).
4. Delete anything created outside Terraform: the Route 53 records, ACM certificate, IAM roles and policies from Steps 4 and 7, access keys or tokens, and finally the state bucket.

---

## Troubleshooting

| Problem | Check |
|---|---|
| `kubectl` times out | Are you on the bastion? Is 443 allowed to the cluster security group? |
| Gateway not `Programmed` | `kubectl describe gateway app-alb-gateway` and controller logs |
| `ImagePullBackOff` | Is the package public and the tag correct? |
| No DNS record | `kubectl logs -n external-dns deploy/external-dns` |
| `503` or unhealthy targets | `kubectl describe httproute <name>` and target health in EC2 |
| PVC stuck `Pending` | EBS CSI pods and the Pod Identity association |
| HPA shows `<unknown>` | Metrics Server running and CPU requests set |

## Licence

See [LICENSE](LICENSE). Original application: Google's Online Boutique microservices demo.
# ParoCyber DevSecOps Pipeline

This repository demonstrates a **beginner-friendly DevSecOps CI/CD pipeline** for a Node.js application with automated testing, code coverage, secret scanning, vulnerability analysis, and code quality checks.

The goal is to help beginners understand CI/CD and DevSecOps concepts while providing a working example.

---

## Project Philosophy

* **Simple first**: Quick setup to run tests, scans, and CI/CD automation
* **Detailed next**: Learn each folder, command, workflow, and concept step by step

---

## Simple Guide

1. **Clone the repository**

```bash
git clone <YOUR_REPO_URL>
cd my-js-app
```

2. **Install dependencies**

```bash
npm install
```

3. **Run tests and generate coverage**

```bash
npm test
```

4. **Check GitHub Actions workflows**

* `.github/workflows/simple.yaml` – Quick/simple pipeline for beginners
* `.github/workflows/detailed.yaml` – Step-by-step pipeline for learning DevSecOps

---

## Project Structure

```text
my-js-app/
├── src/
│   ├── server.js         # Exports Express app for testing
│   └── index.js          # Starts the server
├── __tests__/
│   └── example.test.js   # API tests using Supertest
├── .github/
│   └── workflows/
│       ├── simple.yaml   # Quick CI/CD workflow
│       └── detailed.yaml # Step-by-step workflow
├── .gitignore            # Files/folders Git should ignore
├── package.json          # Project metadata, dependencies, scripts
├── package-lock.json     # Locks dependency versions
├── sonar-project.properties # SonarQube/SonarCloud configuration
└── node_modules/         # Installed packages (auto-generated)
```

---

## Folder/File Purpose

| Folder/File                | Purpose                                       |
| -------------------------- | --------------------------------------------- |
| `src/`                     | Application code                              |
| `__tests__/`               | Unit and API tests (Jest + Supertest)         |
| `.github/workflows/`       | CI/CD automation workflows                    |
| `.gitignore`               | Files to exclude from Git commits             |
| `package.json`             | Project metadata, dependencies, and scripts   |
| `package-lock.json`        | Locks dependency versions for reproducibility |
| `sonar-project.properties` | SonarQube/SonarCloud analysis configuration   |
| `node_modules/`            | Local installed packages (auto-generated)     |

---

## package.json Explained

```json
{
  "name": "my-js-app",
  "version": "1.0.0",
  "description": "A JavaScript project with CI/CD pipeline, Jest, SonarCloud",
  "license": "ISC",
  "type": "commonjs",
  "main": "src/index.js",
  "scripts": {
    "test": "jest --coverage"
  },
  "dependencies": {
    "express": "^5.2.1"
  },
  "devDependencies": {
    "jest": "^30.3.0",
    "supertest": "^6.3.3"
  }
}
```

**Explanation:**

* `dependencies` – Packages required to run the application
* `devDependencies` – Packages for development and testing
* `scripts` – Commands that can be run with `npm run <script>`
* `main` – Entry point of the app
* `type` – Module system (CommonJS)

---

## Application Code

### `src/server.js` – Testable App

```js
const express = require('express');
const app = express();

app.get('/', (req, res) => {
  res.send('Hello World');
});

module.exports = app;
```

### `src/index.js` – Start Server

```js
const app = require('./server');
const PORT = 3000;

app.listen(PORT, () => console.log(`Server running on port ${PORT}`));
```

---

## Tests – `__tests__/example.test.js`

```js
const request = require('supertest');
const app = require('../src/server');

test('GET /', async () => {
  const res = await request(app).get('/');
  expect(res.statusCode).toBe(200);
  expect(res.text).toBe('Hello World');
});
```

---

## .gitignore

```text
node_modules/
dist/
build/
.env
coverage/
.DS_Store
```

---

## CI/CD Workflows

### Simple Workflow – `simple.yaml`

Steps: checkout → install → test → secret scan → Sonar analysis

```yaml
on:
  workflow_dispatch:

jobs:
  pipeline:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0

      - uses: actions/setup-node@v4
        with:
          node-version: 18

      - run: npm install

      - run: npm test -- --coverage

      - uses: gitleaks/gitleaks-action@v2
        env:
          GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}

      - uses: SonarSource/sonarcloud-github-action@v2
        with:
          args: >
            -Dsonar.projectKey=samuel-nartey_my-js-app
            -Dsonar.organization=samuel-nartey
            -Dsonar.javascript.lcov.reportPaths=coverage/lcov.info
        env:
          SONAR_TOKEN: ${{ secrets.SONAR_TOKEN }}
```

---

## SonarCloud vs Self-Hosted SonarQube

| Feature      | SonarCloud    | Self-Hosted SonarQube       |
| ------------ | ------------- | --------------------------- |
| Server Setup | Cloud-hosted  | You manage server           |
| URL          | Not required  | Required (`sonar.host.url`) |
| Token        | Required      | Required                    |
| Plugins      | Pre-installed | Can install custom plugins  |

**Example `sonar-project.properties`**

```properties
# Unique project key
sonar.projectKey=my-js-app

# Source folder
sonar.sources=src

# Test folder
sonar.tests=__tests__

# Jest coverage report
sonar.javascript.lcov.reportPaths=coverage/lcov.info

# Source encoding
sonar.sourceEncoding=UTF-8

# SonarQube server URL (self-hosted only)
sonar.host.url=http://100.26.197.202:9000
```

---

## Optional Improvements

* Add ESLint for code linting
* Configure SonarCloud quality gates
* Dockerize the app and add container scanning
* Extend security scans with Trivy or additional scanners

---

## Conclusion

This repository provides a **complete JavaScript DevSecOps pipeline** with:

* Unit and API testing (Jest + Supertest)
* Coverage reporting
* GitHub Actions CI/CD workflow
* Secret scanning with Gitleaks
* Code quality analysis (SonarCloud or self-hosted SonarQube)

It is beginner-friendly, detailed, and provides a foundation to explore advanced DevSecOps concepts.

---
