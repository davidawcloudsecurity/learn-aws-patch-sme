provider "aws" {
  region = var.region
}

# ============================================================
# VPC + Networking (2 AZs required for Managed AD)
# ============================================================

resource "aws_vpc" "main" {
  count                = var.create_vpc ? 1 : 0
  cidr_block           = var.main_cidr_block
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = var.project_tag }
}

locals {
  vpc_id       = var.create_vpc ? aws_vpc.main[0].id : data.aws_vpc.existing[0].id
  ami_id       = var.custom_ami_id != "" ? var.custom_ami_id : data.aws_ami.windows_2019[0].id
  linux_ami_id = var.custom_linux_ami_id != "" ? var.custom_linux_ami_id : one(data.aws_ami.ubuntu_2204[*].id)
}

data "aws_vpc" "existing" {
  count = var.create_vpc ? 0 : 1
  filter {
    name   = "tag:Name"
    values = [var.project_tag]
  }
}

resource "aws_internet_gateway" "igw" {
  count  = var.create_vpc ? 1 : 0
  vpc_id = local.vpc_id
  tags   = { Name = "${var.project_tag}-igw" }
}

resource "aws_subnet" "public" {
  count                   = var.create_vpc ? length(var.public_subnet_cidrs) : 0
  vpc_id                  = local.vpc_id
  cidr_block              = var.public_subnet_cidrs[count.index]
  availability_zone       = var.azs[count.index]
  map_public_ip_on_launch = true
  tags                    = { Name = "${var.project_tag}-public-${var.azs[count.index]}" }
}

resource "aws_subnet" "private" {
  count             = var.create_vpc ? length(var.private_subnet_cidrs) : 0
  vpc_id            = local.vpc_id
  cidr_block        = var.private_subnet_cidrs[count.index]
  availability_zone = var.azs[count.index]
  tags              = { Name = "${var.project_tag}-private-${var.azs[count.index]}" }
}

resource "aws_eip" "nat" {
  count  = var.create_vpc ? 1 : 0
  domain = "vpc"
  tags   = { Name = "${var.project_tag}-nat-eip" }
}

resource "aws_nat_gateway" "nat" {
  count         = var.create_vpc ? 1 : 0
  allocation_id = aws_eip.nat[0].id
  subnet_id     = aws_subnet.public[0].id
  tags          = { Name = "${var.project_tag}-nat-gw", "auto-delete" = "no" }
  depends_on    = [aws_internet_gateway.igw]
}

resource "aws_route_table" "public" {
  count  = var.create_vpc ? 1 : 0
  vpc_id = local.vpc_id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.igw[0].id
  }
  tags = { Name = "${var.project_tag}-public-rt" }
}

resource "aws_route_table_association" "public" {
  count          = var.create_vpc ? length(aws_subnet.public) : 0
  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public[0].id
}

resource "aws_route_table" "private" {
  count  = var.create_vpc ? 1 : 0
  vpc_id = local.vpc_id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.nat[0].id
  }
  tags = { Name = "${var.project_tag}-private-rt" }
}

resource "aws_route_table_association" "private" {
  count          = var.create_vpc ? length(aws_subnet.private) : 0
  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private[0].id
}

# ============================================================
# AWS Managed Microsoft AD
# ============================================================

resource "aws_directory_service_directory" "managed_ad" {
  name     = var.ad_domain_name
  password = var.ad_admin_password
  edition  = var.ad_edition
  type     = "MicrosoftAD"

  vpc_settings {
    vpc_id     = local.vpc_id
    subnet_ids = aws_subnet.private[*].id
  }

  tags = { Name = "${var.project_tag}-managed-ad", "auto-delete" = "no" }
}

resource "aws_vpc_dhcp_options" "ad_dns" {
  domain_name         = var.ad_domain_name
  domain_name_servers = aws_directory_service_directory.managed_ad.dns_ip_addresses
  tags                = { Name = "${var.project_tag}-ad-dhcp" }
}

resource "aws_vpc_dhcp_options_association" "ad_dns" {
  vpc_id          = local.vpc_id
  dhcp_options_id = aws_vpc_dhcp_options.ad_dns.id
}

# ============================================================
# IAM Role - EC2 instances need SSM + Directory Service access
# ============================================================

resource "aws_iam_role" "ec2_ssm_ad" {
  name = "customer-${var.project_tag}-ec2-ssm-ad-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })

  tags = { Name = "${var.project_tag}-ec2-ssm-ad-role" }
}

resource "aws_iam_role_policy_attachment" "ssm_core" {
  role       = aws_iam_role.ec2_ssm_ad.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy_attachment" "ssm_directory" {
  role       = aws_iam_role.ec2_ssm_ad.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMDirectoryServiceAccess"
}

resource "aws_iam_role_policy" "windows_s3_read" {
  count = length(var.windows_s3_read_buckets) > 0 ? 1 : 0
  name  = "s3-getobject"
  role  = aws_iam_role.ec2_ssm_ad.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid      = "ReadObjects"
      Effect   = "Allow"
      Action   = ["s3:GetObject"]
      Resource = [for b in var.windows_s3_read_buckets : "arn:aws:s3:::${b}/*"]
    }]
  })
}
resource "aws_iam_instance_profile" "ec2_ssm_ad" {
  name = "customer-${var.project_tag}-ec2-ssm-ad-profile"
  role = aws_iam_role.ec2_ssm_ad.name
}

# ============================================================
# SSM Document + Association - Auto AD Domain Join
# ============================================================

resource "aws_ssm_document" "ad_join" {
  name          = "${var.project_tag}-ad-domain-join"
  document_type = "Command"

  content = jsonencode({
    schemaVersion = "2.2"
    description   = "Join Windows instance to AWS Managed AD"
    mainSteps = [{
      action = "aws:domainJoin"
      name   = "domainJoin"
      inputs = {
        directoryId    = aws_directory_service_directory.managed_ad.id
        directoryName  = var.ad_domain_name
        dnsIpAddresses = aws_directory_service_directory.managed_ad.dns_ip_addresses
      }
    }]
  })

  tags = { Name = "${var.project_tag}-ad-join-doc" }
}

resource "aws_ssm_association" "ad_join" {
  name = aws_ssm_document.ad_join.name

  targets {
    key    = "tag:ADJoin"
    values = ["true"]
  }

  depends_on = [aws_directory_service_directory.managed_ad]
}

# ============================================================
# Security Group - Windows ASG (AD + SSM + Patching)
# ============================================================

resource "aws_security_group" "windows_asg" {
  name        = "${var.project_tag}-windows-asg-sg"
  description = "Windows ASG instances: AD-joined, SSM patching"
  vpc_id      = local.vpc_id

  ingress {
    from_port   = 3389
    to_port     = 3389
    protocol    = "tcp"
    cidr_blocks = [var.main_cidr_block]
    description = "RDP from VPC"
  }

  ingress {
    from_port   = 5985
    to_port     = 5986
    protocol    = "tcp"
    cidr_blocks = [var.main_cidr_block]
    description = "WinRM"
  }

  ingress {
    from_port   = 53
    to_port     = 53
    protocol    = "tcp"
    cidr_blocks = [var.main_cidr_block]
    description = "DNS TCP"
  }
  ingress {
    from_port   = 53
    to_port     = 53
    protocol    = "udp"
    cidr_blocks = [var.main_cidr_block]
    description = "DNS UDP"
  }
  ingress {
    from_port   = 88
    to_port     = 88
    protocol    = "tcp"
    cidr_blocks = [var.main_cidr_block]
    description = "Kerberos"
  }
  ingress {
    from_port   = 389
    to_port     = 389
    protocol    = "tcp"
    cidr_blocks = [var.main_cidr_block]
    description = "LDAP"
  }
  ingress {
    from_port   = 445
    to_port     = 445
    protocol    = "tcp"
    cidr_blocks = [var.main_cidr_block]
    description = "SMB"
  }
  ingress {
    from_port   = 636
    to_port     = 636
    protocol    = "tcp"
    cidr_blocks = [var.main_cidr_block]
    description = "LDAPS"
  }

  ingress {
    from_port       = 80
    to_port         = 80
    protocol        = "tcp"
    security_groups = [aws_security_group.alb.id]
    description     = "HTTP from ALB"
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "${var.project_tag}-windows-asg-sg" }
}

# ============================================================
# Windows Server 2019 AMI (latest)
# ============================================================

data "aws_ami" "windows_2019" {
  count       = var.custom_ami_id == "" ? 1 : 0
  most_recent = true
  owners      = ["amazon"]

  filter {
    name   = "name"
    values = ["Windows_Server-2019-English-Full-Base-*"]
  }
  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}

# ============================================================
# Launch Template (with IIS userdata)
# ============================================================

resource "aws_launch_template" "windows" {
  name_prefix   = "${var.project_tag}-win-"
  image_id      = local.ami_id
  instance_type = var.windows_instance_type

  iam_instance_profile {
    name = aws_iam_instance_profile.ec2_ssm_ad.name
  }

  vpc_security_group_ids = [aws_security_group.windows_asg.id]

  tag_specifications {
    resource_type = "instance"
    tags = {
      Name          = "${var.project_tag}-win-asg"
      PatchGroup    = "Windows-Production"
      OS            = "Windows Server 2019"
      ADJoin        = "true"
      "auto-delete" = "no"
    }
  }

  tag_specifications {
    resource_type = "volume"
    tags          = { Name = "${var.project_tag}-win-vol" }
  }

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 2
  }

  user_data = base64encode(<<-EOF
<powershell>
Install-WindowsFeature -Name Web-Server -IncludeManagementTools
Install-WindowsFeature -Name Web-Asp-Net45
Import-Module WebAdministration

# ============================================================
# Shared helper - written inline into each page
# ============================================================

# ============================================================
# default.aspx - just redirects to /login.aspx
# ============================================================
$defaultContent = @"
<%@ Page Language="C#" %>
<script runat="server">
protected void Page_Load(object sender, EventArgs e)
{
    Response.Redirect("/login.aspx", false);
    Context.ApplicationInstance.CompleteRequest();
}
</script>
"@
Set-Content -Path "C:\inetpub\wwwroot\default.aspx" -Value $defaultContent -Encoding UTF8

# ============================================================
# login.aspx - login form only, redirects to /dashboard.aspx
# ============================================================
$loginContent = @"
<%@ Page Language="C#" %>
<%@ Import Namespace="System.Net" %>
<!DOCTYPE html>
<script runat="server">
protected string GetInstanceId()
{
    try
    {
        using (var client = new WebClient())
        {
            client.Headers.Add("X-aws-ec2-metadata-token-ttl-seconds", "21600");
            string token = client.UploadString("http://169.254.169.254/latest/api/token", "PUT", "");
            client.Headers.Add("X-aws-ec2-metadata-token", token);
            return client.DownloadString("http://169.254.169.254/latest/meta-data/instance-id");
        }
    }
    catch { return "N/A"; }
}

protected void Page_Load(object sender, EventArgs e)
{
    // Already logged in - go straight to dashboard
    if (Session["user"] != null)
    {
        Response.Redirect("/dashboard.aspx", false);
        Context.ApplicationInstance.CompleteRequest(); return;
    }

    // Handle login POST
    if (Request.Form["action"] == "login")
    {
        Session["user"]      = Request.Form["username"];
        Session["loginTime"] = DateTime.UtcNow.ToString("yyyy-MM-dd HH:mm:ss UTC");
        Session["loginHost"] = Environment.MachineName;
        Session["count"]     = 0;
        Response.Redirect("/dashboard.aspx", false);
        Context.ApplicationInstance.CompleteRequest(); return;
    }
}
</script>
<html>
<head>
  <title>Login - ASG Session Demo</title>
  <style>
    * { margin: 0; padding: 0; box-sizing: border-box; }
    body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; background: linear-gradient(135deg, #1e3a5f 0%, #0f2027 100%); min-height: 100vh; display: flex; flex-direction: column; align-items: center; justify-content: center; padding: 20px; }
    .top-bar { background: #222; color: #fff; padding: 10px 20px; position: fixed; top: 0; left: 0; width: 100%; z-index: 999; font-size: 0.85em; text-align: center; }
    .top-bar span { color: #4ade80; font-weight: 600; }
    .card { background: #fff; border-radius: 16px; box-shadow: 0 20px 60px rgba(0,0,0,0.3); padding: 40px; max-width: 480px; width: 100%; margin-top: 50px; }
    .header { text-align: center; margin-bottom: 24px; }
    .header h1 { font-size: 1.5em; color: #1e3a5f; margin-bottom: 6px; }
    .header p { color: #6b7280; font-size: 0.85em; }
    .alert { border-radius: 10px; padding: 14px 18px; margin: 12px 0; font-size: 0.85em; }
    .alert-blue { background: #dbeafe; border: 1px solid #93c5fd; color: #1e40af; }
    .login-form { text-align: center; padding: 20px 0; }
    .login-form input[type="text"] { padding: 12px 20px; border: 2px solid #e2e8f0; border-radius: 8px; font-size: 1em; width: 80%; margin-bottom: 12px; display: block; margin-left: auto; margin-right: auto; }
    .login-form input[type="text"]:focus { outline: none; border-color: #3b82f6; }
    .btn { background: linear-gradient(135deg, #3b82f6, #1d4ed8); color: #fff; border: none; padding: 12px 28px; border-radius: 8px; font-size: 0.95em; cursor: pointer; font-weight: 600; width: 80%; }
    .btn:hover { opacity: 0.9; }
    .footer { text-align: center; margin-top: 20px; padding-top: 16px; border-top: 1px solid #e2e8f0; }
    .footer p { color: #94a3b8; font-size: 0.75em; line-height: 1.6; }
  </style>
</head>
<body>
  <div class="top-bar">
    Running on: <span><% Response.Write(Environment.MachineName); %></span>
    &nbsp;|&nbsp; Instance: <span><% Response.Write(GetInstanceId()); %></span>
  </div>

  <div class="card">
    <div class="header">
      <h1>ASG Session Demo</h1>
      <p>Login to see how InProc sessions break during Instance Refresh</p>
    </div>

    <div class="alert alert-blue">
      <strong>Demo:</strong> Login below, then trigger an ASG Instance Refresh.
      Your session will be lost when this instance is replaced.
    </div>

    <form method="post" class="login-form">
      <input type="hidden" name="action" value="login" />
      <input type="text" name="username" placeholder="Enter your name" required />
      <button type="submit" class="btn">Login</button>
    </form>

    <div class="footer">
      <p>Session Mode: <strong>InProc (Server Memory)</strong><br/>
      Sticky sessions: enabled - pins you to this instance<br/>
      Instance Refresh will terminate this instance and break your session</p>
    </div>
  </div>
</body>
</html>
"@
Set-Content -Path "C:\inetpub\wwwroot\login.aspx" -Value $loginContent -Encoding UTF8

# ============================================================
# dashboard.aspx - logged in view, logout redirects to /login.aspx
# ============================================================
$dashboardContent = @"
<%@ Page Language="C#" %>
<%@ Import Namespace="System.Net" %>
<!DOCTYPE html>
<script runat="server">
protected string GetInstanceId()
{
    try
    {
        using (var client = new WebClient())
        {
            client.Headers.Add("X-aws-ec2-metadata-token-ttl-seconds", "21600");
            string token = client.UploadString("http://169.254.169.254/latest/api/token", "PUT", "");
            client.Headers.Add("X-aws-ec2-metadata-token", token);
            return client.DownloadString("http://169.254.169.254/latest/meta-data/instance-id");
        }
    }
    catch { return "N/A"; }
}

protected void Page_Load(object sender, EventArgs e)
{
    // Not logged in - send to login page
    if (Session["user"] == null)
    {
        Response.Redirect("/login.aspx", false);
        Context.ApplicationInstance.CompleteRequest(); return;
    }

    // Handle logout POST
    if (Request.Form["action"] == "logout")
    {
        Session.Abandon();
        Response.Redirect("/login.aspx", false);
        Context.ApplicationInstance.CompleteRequest(); return;
    }

    // Increment page view counter on every GET
    Session["count"] = (int)Session["count"] + 1;
}
</script>
<html>
<head>
  <title>Dashboard - ASG Session Demo</title>
  <style>
    * { margin: 0; padding: 0; box-sizing: border-box; }
    body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; background: linear-gradient(135deg, #1e3a5f 0%, #0f2027 100%); min-height: 100vh; display: flex; flex-direction: column; align-items: center; justify-content: center; padding: 20px; }
    .top-bar { background: #222; color: #fff; padding: 10px 20px; position: fixed; top: 0; left: 0; width: 100%; z-index: 999; font-size: 0.85em; text-align: center; }
    .top-bar span { color: #4ade80; font-weight: 600; }
    .card { background: #fff; border-radius: 16px; box-shadow: 0 20px 60px rgba(0,0,0,0.3); padding: 40px; max-width: 600px; width: 100%; margin-top: 50px; }
    .header { text-align: center; margin-bottom: 24px; }
    .header h1 { font-size: 1.5em; color: #1e3a5f; margin-bottom: 6px; }
    .header p { color: #6b7280; font-size: 0.85em; }
    .alert { border-radius: 10px; padding: 14px 18px; margin: 12px 0; font-size: 0.85em; }
    .alert-green { background: #dcfce7; border: 1px solid #86efac; color: #166534; }
    .alert-red { background: #fee2e2; border: 1px solid #fca5a5; color: #991b1b; }
    .alert-blue { background: #dbeafe; border: 1px solid #93c5fd; color: #1e40af; }
    .info-grid { display: grid; gap: 10px; margin: 20px 0; }
    .info-item { background: #f8fafc; border: 1px solid #e2e8f0; border-radius: 10px; padding: 14px 18px; display: flex; justify-content: space-between; align-items: center; }
    .info-item .label { font-size: 0.8em; color: #64748b; font-weight: 500; text-transform: uppercase; letter-spacing: 0.5px; }
    .info-item .value { font-family: monospace; font-size: 0.85em; color: #1e293b; font-weight: 600; }
    .counter-item { background: linear-gradient(135deg, #3b82f6, #1d4ed8); border: none; }
    .counter-item .label { color: rgba(255,255,255,0.8); }
    .counter-item .value { color: #fff; font-size: 1.3em; }
    .section-title { font-size: 0.75em; color: #94a3b8; text-transform: uppercase; letter-spacing: 1px; margin: 16px 0 8px; font-weight: 600; }
    .btn { background: linear-gradient(135deg, #ef4444, #b91c1c); color: #fff; border: none; padding: 12px 28px; border-radius: 8px; font-size: 0.95em; cursor: pointer; font-weight: 600; }
    .btn:hover { opacity: 0.9; }
    .badge { display: inline-block; font-size: 0.7em; padding: 3px 10px; border-radius: 20px; font-weight: 600; }
    .badge-green { background: #dcfce7; color: #166534; }
    .badge-yellow { background: #fef3c7; color: #92400e; }
    .footer { text-align: center; margin-top: 20px; padding-top: 16px; border-top: 1px solid #e2e8f0; }
    .footer p { color: #94a3b8; font-size: 0.75em; line-height: 1.6; }
  </style>
</head>
<body>
  <div class="top-bar">
    Running on: <span><% Response.Write(Environment.MachineName); %></span>
    &nbsp;|&nbsp; Instance: <span><% Response.Write(GetInstanceId()); %></span>
  </div>

  <div class="card">
    <div class="header">
      <h1>Dashboard</h1>
      <p>ASG Instance Refresh & Session Demo</p>
    </div>

    <div class="alert alert-green">
      Welcome back, <strong><% Response.Write(Session["user"]); %></strong>
      <span class="badge badge-green">SESSION ACTIVE</span>
    </div>

    <div class="section-title">Current Server</div>
    <div class="info-grid">
      <div class="info-item">
        <span class="label">Hostname</span>
        <span class="value"><% Response.Write(Environment.MachineName); %></span>
      </div>
      <div class="info-item">
        <span class="label">Instance ID</span>
        <span class="value"><% Response.Write(GetInstanceId()); %></span>
      </div>
    </div>

    <div class="section-title">Session State (InProc - Server Memory)</div>
    <div class="info-grid">
      <div class="info-item">
        <span class="label">Session ID</span>
        <span class="value"><% Response.Write(Session.SessionID.Substring(0, 16) + "..."); %></span>
      </div>
      <div class="info-item">
        <span class="label">Logged in at</span>
        <span class="value"><% Response.Write(Session["loginTime"]); %></span>
      </div>
      <div class="info-item">
        <span class="label">Original Host</span>
        <span class="value"><% Response.Write(Session["loginHost"]); %></span>
      </div>
      <div class="info-item counter-item">
        <span class="label">Page Views This Session</span>
        <span class="value"><% Response.Write(Session["count"]); %></span>
      </div>
    </div>

    <% if ((string)Session["loginHost"] != Environment.MachineName) { %>
      <div class="alert alert-red">
        <strong>SESSION MISMATCH!</strong> You logged in on
        <strong><% Response.Write(Session["loginHost"]); %></strong> but are now on
        <strong><% Response.Write(Environment.MachineName); %></strong>.
        Your original instance was terminated during Instance Refresh!
      </div>
    <% } else { %>
      <div class="alert alert-blue">
        Still on the same host. Trigger an Instance Refresh to see session loss.
      </div>
    <% } %>

    <div style="text-align:center; margin-top:16px;">
      <form method="post">
        <input type="hidden" name="action" value="logout" />
        <button type="submit" class="btn">Logout</button>
      </form>
    </div>

    <div class="footer">
      <p>
        <strong>What this demo proves:</strong><br/>
        1. Sysprep gives each ASG instance a unique hostname<br/>
        2. InProc sessions are lost when the instance is terminated<br/>
        3. Sticky sessions only work while the server is alive<br/>
        4. Solution: Use Redis/DynamoDB for session state, or JWT tokens
      </p>
      <p style="margin-top:8px;">
        Session Mode: <span class="badge badge-yellow">InProc (Server Memory)</span>
      </p>
    </div>
  </div>
</body>
</html>
"@
Set-Content -Path "C:\inetpub\wwwroot\dashboard.aspx" -Value $dashboardContent -Encoding UTF8

# Remove default IIS pages
Remove-Item -Path "C:\inetpub\wwwroot\iisstart.htm" -ErrorAction SilentlyContinue
Remove-Item -Path "C:\inetpub\wwwroot\iisstart.png" -ErrorAction SilentlyContinue

# Install URL Rewrite module (required for IIS URL rewriting)
$urlRewriteMsi = "C:\urlrewrite2.msi"
Invoke-WebRequest -Uri "https://download.microsoft.com/download/1/2/8/128E2E22-C1B9-44A4-BE2A-5859ED1D4592/rewrite_amd64_en-US.msi" -OutFile $urlRewriteMsi
Start-Process msiexec.exe -ArgumentList "/i $urlRewriteMsi /quiet /norestart" -Wait

# Create web.config with URL rewrite rules
$webConfig = @"
<?xml version="1.0" encoding="UTF-8"?>
<configuration>
  <system.webServer>
    <rewrite>
      <rules>
        <rule name="login to login.aspx" stopProcessing="true">
          <match url="^login$" />
          <action type="Rewrite" url="/login.aspx" />
        </rule>
        <rule name="dashboard to dashboard.aspx" stopProcessing="true">
          <match url="^dashboard$" />
          <action type="Rewrite" url="/dashboard.aspx" />
        </rule>
      </rules>
    </rewrite>
  </system.webServer>
</configuration>
"@
Set-Content -Path "C:\inetpub\wwwroot\web.config" -Value $webConfig -Encoding UTF8

# login.aspx - after successful login, redirect to /dashboard
(Get-Content "C:\inetpub\wwwroot\login.aspx") -replace 'Redirect\("/dashboard\.aspx"', 'Redirect("/dashboard"' | Set-Content "C:\inetpub\wwwroot\login.aspx"

# login.aspx - if already logged in, redirect to /dashboard
(Get-Content "C:\inetpub\wwwroot\login.aspx") -replace 'Redirect\("/dashboard\.aspx"', 'Redirect("/dashboard"' | Set-Content "C:\inetpub\wwwroot\login.aspx"

# dashboard.aspx - if not logged in, redirect to /login
(Get-Content "C:\inetpub\wwwroot\dashboard.aspx") -replace 'Redirect\("/login\.aspx"', 'Redirect("/login"' | Set-Content "C:\inetpub\wwwroot\dashboard.aspx"

# dashboard.aspx - after logout, redirect to /login
(Get-Content "C:\inetpub\wwwroot\dashboard.aspx") -replace 'Redirect\("/login\.aspx"', 'Redirect("/login"' | Set-Content "C:\inetpub\wwwroot\dashboard.aspx"
iisreset /restart
</powershell>
EOF
  )

  lifecycle { create_before_destroy = true }

  tags = { Name = "${var.project_tag}-win-launch-template" }
}

# ============================================================
# Auto Scaling Group
# ============================================================

resource "aws_autoscaling_group" "windows" {
  name                      = "${var.project_tag}-windows-asg"
  desired_capacity          = var.asg_desired_capacity
  min_size                  = var.asg_min_size
  max_size                  = var.asg_max_size
  vpc_zone_identifier       = aws_subnet.private[*].id
  health_check_type         = "EC2"
  wait_for_capacity_timeout = "15m"

  launch_template {
    id      = aws_launch_template.windows.id
    version = "$Latest"
  }

  instance_refresh {
    strategy = "Rolling"
    preferences {
      min_healthy_percentage = 50
    }
  }

  tag {
    key                 = "Name"
    value               = "${var.project_tag}-win-asg"
    propagate_at_launch = true
  }
  tag {
    key                 = "PatchGroup"
    value               = "Windows-Production"
    propagate_at_launch = true
  }
  tag {
    key                 = "auto-delete"
    value               = "no"
    propagate_at_launch = true
  }

  depends_on = [
    aws_nat_gateway.nat
  ]
}

# ============================================================
# ALB Security Group
# ============================================================

resource "aws_security_group" "alb" {
  name        = "${var.project_tag}-alb-sg"
  description = "ALB security group - allows HTTP/HTTPS from VPC CIDR"
  vpc_id      = local.vpc_id

  ingress {
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = [var.main_cidr_block]
    description = "HTTP from VPC"
  }

  ingress {
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = [var.main_cidr_block]
    description = "HTTPS from VPC"
  }
  ingress {
    from_port       = 80
    to_port         = 80
    protocol        = "tcp"
    prefix_list_ids = [data.aws_ec2_managed_prefix_list.cloudfront_origin.id]
    description     = "HTTP from CloudFront"
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
    description = "All outbound"
  }

  tags = { Name = "${var.project_tag}-alb-sg" }
}

# ============================================================
# Application Load Balancer
# ============================================================

resource "aws_lb" "main" {
  name               = "${var.project_tag}-alb"
  internal           = false
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb.id]
  subnets            = aws_subnet.public[*].id

  tags = { Name = "${var.project_tag}-alb", "auto-delete" = "no" }
}

resource "aws_lb_target_group" "windows" {
  name     = "${var.project_tag}-tg"
  port     = 80
  protocol = "HTTP"
  vpc_id   = local.vpc_id

  health_check {
    enabled             = true
    path                = "/"
    port                = "traffic-port"
    protocol            = "HTTP"
    healthy_threshold   = 3
    unhealthy_threshold = 3
    timeout             = 5
    interval            = 30
    matcher             = "200-399"
  }

  # Sticky sessions enabled so login/logout flow works correctly
  # with InProc session state across multiple instances.
  # This also means instance refresh will visibly break the session
  # when the pinned instance is terminated - which is the demo point.
  stickiness {
    enabled         = false
    type            = "lb_cookie"
    cookie_duration = 86400
  }

  tags = { Name = "${var.project_tag}-tg" }
}

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.main.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.windows.arn
  }
}

resource "aws_autoscaling_attachment" "alb" {
  autoscaling_group_name = aws_autoscaling_group.windows.name
  lb_target_group_arn    = aws_lb_target_group.windows.arn
}
# ============================================================
# CloudFront in front of the ALB
# ============================================================
# The ALB only listens on HTTP:80, so CloudFront talks to it over HTTP and
# serves viewers over HTTPS with the default *.cloudfront.net certificate.
# Caching is disabled and all cookies/headers/query strings are forwarded,
# because the ASPX pages are dynamic and use ASP.NET session cookies.

# AWS-managed list of CloudFront origin-facing IP ranges (used in the ALB SG)
data "aws_ec2_managed_prefix_list" "cloudfront_origin" {
  name = "com.amazonaws.global.cloudfront.origin-facing"
}

data "aws_cloudfront_cache_policy" "caching_disabled" {
  name = "Managed-CachingDisabled"
}

data "aws_cloudfront_origin_request_policy" "all_viewer" {
  name = "Managed-AllViewer"
}

resource "aws_cloudfront_distribution" "alb" {
  enabled         = true
  comment         = "${var.project_tag} - ALB origin"
  price_class     = "PriceClass_100"
  is_ipv6_enabled = true

  origin {
    origin_id   = "alb"
    domain_name = aws_lb.main.dns_name

    custom_origin_config {
      http_port              = 80
      https_port             = 443
      origin_protocol_policy = "http-only"
      origin_ssl_protocols   = ["TLSv1.2"]
    }
  }

  default_cache_behavior {
    target_origin_id         = "alb"
    viewer_protocol_policy   = "redirect-to-https"
    allowed_methods          = ["GET", "HEAD", "OPTIONS", "PUT", "POST", "PATCH", "DELETE"]
    cached_methods           = ["GET", "HEAD"]
    cache_policy_id          = data.aws_cloudfront_cache_policy.caching_disabled.id
    origin_request_policy_id = data.aws_cloudfront_origin_request_policy.all_viewer.id
    compress                 = true
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    cloudfront_default_certificate = true
  }

  tags = { Name = "${var.project_tag}-cloudfront" }
}

# ============================================================
# VPC Block Public Access exclusion for the ALB subnets
# ============================================================
# The account has VPC Block Public Access set to "block-ingress" in this
# Region, which drops all inbound traffic through the internet gateway,
# including CloudFront -> internet-facing ALB. These exclusions re-allow
# internet traffic only for the public subnets that hold the ALB. The ALB
# security group still limits inbound to the CloudFront origin-facing
# prefix list. Private subnets (Windows ASG, AD) stay blocked.

resource "aws_vpc_block_public_access_exclusion" "alb_public" {
  count                           = length(aws_subnet.public)
  subnet_id                       = aws_subnet.public[count.index].id
  internet_gateway_exclusion_mode = "allow-bidirectional"

  tags = { Name = "${var.project_tag}-bpa-exclusion-${aws_subnet.public[count.index].availability_zone}" }
}

# ============================================================
# Ubuntu 22.04 AMI (latest)
# ============================================================

data "aws_ami" "ubuntu_2204" {
  count       = var.enable_ubuntu_instances ? 1 : 0
  most_recent = true
  owners      = ["099720109477"]

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd/ubuntu-jammy-22.04-amd64-server-*"]
  }
  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}

# ============================================================
# Security Group - Linux Ubuntu Standalone
# ============================================================

resource "aws_security_group" "linux_ubuntu" {
  count       = var.enable_ubuntu_instances ? 1 : 0
  name        = "${var.project_tag}-linux-ubuntu-sg"
  description = "Linux Ubuntu standalone instance: SSM patching"
  vpc_id      = local.vpc_id

  ingress {
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = [var.main_cidr_block]
    description = "SSH from VPC"
  }

  ingress {
    from_port       = 80
    to_port         = 80
    protocol        = "tcp"
    security_groups = [aws_security_group.alb.id]
    description     = "HTTP from ALB"
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "${var.project_tag}-linux-ubuntu-sg" }
}

# ============================================================
# IAM Role - Lambda for ASG State Change
# ============================================================

resource "aws_iam_role" "asg_state_change_lambda" {
  name = "customer-asg-state-change-lambda-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
    }]
  })

  tags = { Name = "${var.project_tag}-asg-state-change-lambda-role" }
}

resource "aws_iam_role_policy_attachment" "lambda_basic" {
  role       = aws_iam_role.asg_state_change_lambda.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

resource "aws_iam_role_policy" "lambda_asg_access" {
  name = "asg-enter-exit-standby-policy"
  role = aws_iam_role.asg_state_change_lambda.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "autoscaling:EnterStandby",
          "autoscaling:ExitStandby",
          "autoscaling:DescribeAutoScalingGroups",
          "autoscaling:DescribeAutoScalingInstances",
          "autoscaling:UpdateAutoScalingGroup",
          "autoscaling:SetDesiredCapacity",
          "ec2:DescribeInstances",
          "ec2:DescribeInstanceStatus",
          "ec2:CreateTags"
        ]
        Resource = "*"
      }
    ]
  })
}

# ============================================================
# IAM Role - Lambda for AWS-UpdateCloudFormationStack (LambdaAssumeRole)
# Updates the CloudFormation stack that owns the Windows ASG (SR-poc)
# ============================================================

data "aws_caller_identity" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  # Instance profile the SR-poc launch template uses today, plus the one Terraform manages
  cfn_passable_role_arns = distinct([
    aws_iam_role.ec2_ssm_ad.arn,
    "arn:aws:iam::${local.account_id}:role/${var.project_tag}-ec2-ssm-ad-role",
  ])
  cfn_instance_profile_arns = distinct([
    aws_iam_instance_profile.ec2_ssm_ad.arn,
    "arn:aws:iam::${local.account_id}:instance-profile/${var.project_tag}-ec2-ssm-ad-profile",
  ])
}

resource "aws_iam_role" "cfn_update_lambda" {
  name = "${var.asg_cfn_stack_name}-update-stack-lambda-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
    }]
  })

  tags = { Name = "${var.asg_cfn_stack_name}-update-stack-lambda-role" }
}

resource "aws_iam_role_policy_attachment" "cfn_update_lambda_basic" {
  role       = aws_iam_role.cfn_update_lambda.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

resource "aws_iam_role_policy" "cfn_update_lambda" {
  name = "update-${var.asg_cfn_stack_name}"
  role = aws_iam_role.cfn_update_lambda.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      [
        {
          Sid    = "UpdateStack"
          Effect = "Allow"
          Action = [
            "cloudformation:UpdateStack",
            "cloudformation:DescribeStacks",
            "cloudformation:DescribeStackEvents",
            "cloudformation:DescribeStackResources",
          ]
          Resource = "arn:aws:cloudformation:${var.region}:${local.account_id}:stack/${var.asg_cfn_stack_name}/*"
        },
        {
          Sid    = "StackResources"
          Effect = "Allow"
          Action = [
            "ec2:Describe*",
            "ec2:CreateLaunchTemplateVersion",
            "ec2:ModifyLaunchTemplate",
            "ec2:CreateTags",
            "ec2:AuthorizeSecurityGroupIngress",
            "ec2:RevokeSecurityGroupIngress",
            "ec2:AuthorizeSecurityGroupEgress",
            "ec2:RevokeSecurityGroupEgress",
            "autoscaling:Describe*",
            "autoscaling:UpdateAutoScalingGroup",
            "autoscaling:CreateOrUpdateTags",
            "elasticloadbalancing:Describe*",
          ]
          Resource = "*"
        },
        {
          Sid      = "PassInstanceRole"
          Effect   = "Allow"
          Action   = ["iam:PassRole"]
          Resource = local.cfn_passable_role_arns
        },
        {
          Sid      = "ReadInstanceProfile"
          Effect   = "Allow"
          Action   = ["iam:GetInstanceProfile"]
          Resource = local.cfn_instance_profile_arns
        },
      ],
      var.cfn_template_bucket == "" ? [] : [
        {
          Sid      = "ReadTemplate"
          Effect   = "Allow"
          Action   = ["s3:GetObject"]
          Resource = "arn:aws:s3:::${var.cfn_template_bucket}/*"
        },
      ]
    )
  })
}

# ============================================================
# IAM Role - Linux EC2 (SSM only, no AD)
# ============================================================

resource "aws_iam_role" "ec2_ssm_linux" {
  count = var.enable_ubuntu_instances ? 1 : 0
  name  = "${var.project_tag}-ec2-ssm-linux-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })

  tags = { Name = "${var.project_tag}-ec2-ssm-linux-role" }
}

resource "aws_iam_role_policy_attachment" "ssm_core_linux" {
  count      = var.enable_ubuntu_instances ? 1 : 0
  role       = aws_iam_role.ec2_ssm_linux[0].name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "ec2_ssm_linux" {
  count = var.enable_ubuntu_instances ? 1 : 0
  name  = "customer-${var.project_tag}-ec2-ssm-linux-profile"
  role  = aws_iam_role.ec2_ssm_linux[0].name
}

# ============================================================
# Linux Ubuntu Standalone Instance
# ============================================================

resource "aws_instance" "linux_ubuntu" {
  count                  = var.enable_ubuntu_instances ? 1 : 0
  ami                    = "ami-02fd066b86800f60c"
  instance_type          = var.linux_instance_type
  subnet_id              = aws_subnet.private[0].id
  vpc_security_group_ids = [aws_security_group.linux_ubuntu[0].id]
  iam_instance_profile   = aws_iam_instance_profile.ec2_ssm_linux[0].name

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 2
  }

  tags = {
    Name          = "${var.project_tag}-linux-ubuntu"
    PatchGroup    = "Linux-Production"
    OS            = "Ubuntu 22.04"
    "auto-delete" = "no"
  }

  depends_on = [aws_nat_gateway.nat]
}

# ============================================================
# SSM Patch Baseline (Ubuntu/Linux)
# ============================================================

resource "aws_ssm_patch_baseline" "ubuntu" {
  count            = var.enable_ubuntu_instances ? 1 : 0
  name             = "${var.project_tag}-ubuntu-baseline"
  operating_system = "UBUNTU"

  approval_rule {
    approve_after_days = 0
    compliance_level   = "CRITICAL"

    patch_filter {
      key    = "PRIORITY"
      values = ["Required", "Important"]
    }
  }

  approval_rule {
    approve_after_days = 0
    compliance_level   = "HIGH"

    patch_filter {
      key    = "PRIORITY"
      values = ["Standard", "Optional"]
    }
  }

  tags = { Name = "${var.project_tag}-ubuntu-patch-baseline" }
}

resource "aws_ssm_patch_group" "ubuntu" {
  count       = var.enable_ubuntu_instances ? 1 : 0
  baseline_id = aws_ssm_patch_baseline.ubuntu[0].id
  patch_group = "Linux-Production"
}

# ============================================================
# SSM Maintenance Window Target - Linux
# ============================================================

resource "aws_ssm_maintenance_window_target" "patch_linux" {
  count         = var.enable_ubuntu_instances ? 1 : 0
  window_id     = aws_ssm_maintenance_window.patch.id
  name          = "${var.project_tag}-patch-targets-linux"
  resource_type = "INSTANCE"

  targets {
    key    = "tag:PatchGroup"
    values = ["Linux-Production"]
  }
}

resource "aws_ssm_maintenance_window_task" "patch_linux" {
  count           = var.enable_ubuntu_instances ? 1 : 0
  window_id       = aws_ssm_maintenance_window.patch.id
  name            = "${var.project_tag}-run-patch-baseline-linux"
  task_type       = "RUN_COMMAND"
  task_arn        = "AWS-RunPatchBaseline"
  priority        = 2
  max_concurrency = "50%"
  max_errors      = "25%"

  targets {
    key    = "WindowTargetIds"
    values = [aws_ssm_maintenance_window_target.patch_linux[0].id]
  }

  task_invocation_parameters {
    run_command_parameters {
      timeout_seconds = 3600

      parameter {
        name   = "Operation"
        values = ["Install"]
      }
      parameter {
        name   = "RebootOption"
        values = ["RebootIfNeeded"]
      }
    }
  }
}

# ============================================================
# SSM Patch Baseline (Windows)
# ============================================================

resource "aws_ssm_patch_baseline" "windows" {
  name             = "${var.project_tag}-windows-baseline"
  operating_system = "WINDOWS"

  approval_rule {
    approve_after_days = 0
    compliance_level   = "CRITICAL"

    patch_filter {
      key    = "CLASSIFICATION"
      values = ["CriticalUpdates", "SecurityUpdates"]
    }
    patch_filter {
      key    = "MSRC_SEVERITY"
      values = ["Critical", "Important"]
    }
  }

  approval_rule {
    approve_after_days = 0
    compliance_level   = "HIGH"

    patch_filter {
      key    = "CLASSIFICATION"
      values = ["UpdateRollups", "Updates"]
    }
  }

  tags = { Name = "${var.project_tag}-windows-patch-baseline" }
}

resource "aws_ssm_patch_group" "windows" {
  baseline_id = aws_ssm_patch_baseline.windows.id
  patch_group = "Windows-Production"
}

# ============================================================
# SSM Maintenance Window + Task
# ============================================================

resource "aws_ssm_maintenance_window" "patch" {
  name                       = "${var.project_tag}-patch-window"
  schedule                   = var.patch_schedule
  duration                   = var.patch_window_duration
  cutoff                     = var.patch_window_cutoff
  allow_unassociated_targets = false
  tags                       = { Name = "${var.project_tag}-patch-window" }
}

resource "aws_ssm_maintenance_window_target" "patch" {
  window_id     = aws_ssm_maintenance_window.patch.id
  name          = "${var.project_tag}-patch-targets"
  resource_type = "INSTANCE"

  targets {
    key    = "tag:PatchGroup"
    values = ["Windows-Production"]
  }
}

resource "aws_ssm_maintenance_window_task" "patch" {
  window_id       = aws_ssm_maintenance_window.patch.id
  name            = "${var.project_tag}-run-patch-baseline"
  task_type       = "RUN_COMMAND"
  task_arn        = "AWS-RunPatchBaseline"
  priority        = 1
  max_concurrency = "50%"
  max_errors      = "25%"

  targets {
    key    = "WindowTargetIds"
    values = [aws_ssm_maintenance_window_target.patch.id]
  }

  task_invocation_parameters {
    run_command_parameters {
      timeout_seconds = 3600

      parameter {
        name   = "Operation"
        values = ["Install"]
      }
      parameter {
        name   = "RebootOption"
        values = ["RebootIfNeeded"]
      }
    }
  }
}

# ============================================================
# Outputs
# ============================================================

output "vpc_id" {
  description = "VPC ID"
  value       = local.vpc_id
}

output "managed_ad_id" {
  description = "Managed AD directory ID"
  value       = aws_directory_service_directory.managed_ad.id
}

output "managed_ad_dns_ips" {
  description = "Managed AD DNS IPs"
  value       = aws_directory_service_directory.managed_ad.dns_ip_addresses
}

output "asg_name" {
  description = "Windows ASG name"
  value       = aws_autoscaling_group.windows.name
}

output "patch_baseline_id" {
  description = "SSM Patch Baseline ID"
  value       = aws_ssm_patch_baseline.windows.id
}

output "maintenance_window_id" {
  description = "SSM Maintenance Window ID"
  value       = aws_ssm_maintenance_window.patch.id
}

output "ami_id" {
  description = "AMI ID used by the launch template"
  value       = local.ami_id
}

output "alb_dns_name" {
  description = "ALB DNS name"
  value       = aws_lb.main.dns_name
}

output "alb_arn" {
  description = "ALB ARN"
  value       = aws_lb.main.arn
}

output "alb_target_group_arn" {
  description = "ALB Target Group ARN"
  value       = aws_lb_target_group.windows.arn
}

output "linux_ubuntu_instance_id" {
  description = "Linux Ubuntu standalone instance ID"
  value       = one(aws_instance.linux_ubuntu[*].id)
}

output "linux_ubuntu_private_ip" {
  description = "Linux Ubuntu private IP"
  value       = one(aws_instance.linux_ubuntu[*].private_ip)
}

output "ubuntu_patch_baseline_id" {
  description = "SSM Patch Baseline ID (Ubuntu)"
  value       = one(aws_ssm_patch_baseline.ubuntu[*].id)
}

output "cfn_update_lambda_role_arn" {
  description = "Use as LambdaAssumeRole for AWS-UpdateCloudFormationStack"
  value       = aws_iam_role.cfn_update_lambda.arn
}

output "cloudfront_domain_name" {
  description = "CloudFront URL for the ALB (https://<this>)"
  value       = aws_cloudfront_distribution.alb.domain_name
}
