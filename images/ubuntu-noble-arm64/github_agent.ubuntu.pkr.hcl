packer {
  required_plugins {
    amazon = {
      version = ">= 0.0.2"
      source  = "github.com/hashicorp/amazon"
    }
  }
}

variable "runner_version" {
  description = "The version (no v prefix) of the runner software to install https://github.com/actions/runner/releases. The latest release will be fetched from GitHub if not provided."
  default     = null
}

variable "region" {
  description = "The region to build the image in"
  type        = string
  default     = "eu-west-1"
}

variable "security_group_id" {
  description = "The ID of the security group Packer will associate with the builder to enable access"
  type        = string
  default     = null
}

variable "subnet_id" {
  description = "If using VPC, the ID of the subnet, such as subnet-12345def, where Packer will launch the EC2 instance. This field is required if you are using an non-default VPC"
  type        = string
  default     = null
}

variable "associate_public_ip_address" {
  description = "If using a non-default VPC, there is no public IP address assigned to the EC2 instance. If you specified a public subnet, you probably want to set this to true. Otherwise the EC2 instance won't have access to the internet"
  type        = string
  default     = null
}

variable "instance_type" {
  description = "The instance type Packer will use for the builder"
  type        = string
  default     = "c6g.xlarge"
}

variable "iam_instance_profile" {
  description = "IAM instance profile Packer will use for the builder. An empty string (default) means no profile will be assigned."
  type        = string
  default     = ""
}

variable "root_volume_size_gb" {
  type    = number
  default = 25
}

variable "ebs_delete_on_termination" {
  description = "Indicates whether the EBS volume is deleted on instance termination."
  type        = bool
  default     = true
}

variable "global_tags" {
  description = "Tags to apply to everything"
  type        = map(string)
  default     = {}
}

variable "ami_tags" {
  description = "Tags to apply to the AMI"
  type        = map(string)
  default     = {}
}

variable "snapshot_tags" {
  description = "Tags to apply to the snapshot"
  type        = map(string)
  default     = {}
}

variable "custom_shell_commands" {
  description = "Additional commands to run on the EC2 instance, to customize the instance, like installing packages"
  type        = list(string)
  default     = []
}

variable "runner_username" {
  description = "Name of the default user account"
  type        = string
  default     = "runner"
}


variable "temporary_security_group_source_public_ip" {
  description = "When enabled, use public IP of the host (obtained from https://checkip.amazonaws.com) as CIDR block to be authorized access to the instance, when packer is creating a temporary security group. Note: If you specify `security_group_id` then this input is ignored."
  type        = bool
  default     = false
}

data "http" github_runner_release_json {
  url = "https://api.github.com/repos/actions/runner/releases/latest"
  request_headers = {
    Accept = "application/vnd.github+json"
    X-GitHub-Api-Version : "2022-11-28"
  }
}

data "http" convex_rust_toolchain {
  url = "https://raw.githubusercontent.com/convex/convex-backend/main/rust-toolchain"
}

locals {
  runner_version = coalesce(var.runner_version, trimprefix(jsondecode(data.http.github_runner_release_json.body).tag_name, "v"))
  user_data      = <<-EOT
  #cloud-config
  system_info:
    default_user:
        name: ${var.runner_username}
  EOT
}

source "amazon-ebs" "githubrunner" {
  ami_name                                  = "github-runner-ubuntu-noble-arm64-${formatdate("YYYYMMDDhhmm", timestamp())}"
  instance_type                             = var.instance_type
  iam_instance_profile                      = var.iam_instance_profile
  region                                    = var.region
  security_group_id                         = var.security_group_id
  subnet_id                                 = var.subnet_id
  associate_public_ip_address               = var.associate_public_ip_address
  temporary_security_group_source_public_ip = var.temporary_security_group_source_public_ip

  source_ami_filter {
    filters = {
      name                = "*ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-arm64-server-*"
      root-device-type    = "ebs"
      virtualization-type = "hvm"
    }
    most_recent = true
    owners      = ["099720109477"]
  }
  ssh_username = var.runner_username
  tags = merge(
    var.global_tags,
    var.ami_tags,
    {
      OS_Version    = "ubuntu-noble"
      Base_AMI_Name = "{{ .SourceAMIName }}"
  })
  snapshot_tags = merge(
    var.global_tags,
    var.snapshot_tags,
  )

  launch_block_device_mappings {
    device_name           = "/dev/sda1"
    volume_size           = "${var.root_volume_size_gb}"
    volume_type           = "gp3"
    delete_on_termination = "${var.ebs_delete_on_termination}"
  }

  user_data = local.user_data
}

build {
  name = "githubactions-runner"
  sources = [
    "source.amazon-ebs.githubrunner"
  ]
  provisioner "file" {
    content     = local.user_data
    destination = "/tmp/defaults.cfg"
  }
  provisioner "shell" {
    inline = [
      "sudo mv /tmp/defaults.cfg /etc/cloud/cloud.cfg.d/defaults.cfg"
    ]
  }
  provisioner "file" {
    destination = "/tmp/install-librocksdb.sh"
    content     = <<-EOF
#!/bin/bash
set -eou pipefail
cd /tmp
git clone --depth 1 --branch v8.10.0 https://github.com/facebook/rocksdb.git
cd rocksdb
make -j8 shared_lib
cp -d librocksdb.so* /lib/
# Emit pkg-config metadata so `pkg-config rocksdb` resolves; without a .pc,
# consumers that gate on it (e.g. mise's ROCKSDB_COMPILE) rebuild rocksdb from
# source. Version parsed from the built headers so it can't drift from the lib.
maj=$(sed -n 's/#define ROCKSDB_MAJOR \([0-9]*\)/\1/p' include/rocksdb/version.h)
min=$(sed -n 's/#define ROCKSDB_MINOR \([0-9]*\)/\1/p' include/rocksdb/version.h)
pat=$(sed -n 's/#define ROCKSDB_PATCH \([0-9]*\)/\1/p' include/rocksdb/version.h)
mkdir -p /usr/lib/pkgconfig
printf 'Name: rocksdb\nDescription: RocksDB\nVersion: %s.%s.%s\nLibs: -L/usr/lib -lrocksdb\nCflags: -I/usr/include\n' "$maj" "$min" "$pat" > /usr/lib/pkgconfig/rocksdb.pc
EOF
  }
  provisioner "shell" {
    environment_vars = [
      "DEBIAN_FRONTEND=noninteractive"
    ]
    inline = concat([
      "sudo cloud-init status --wait",
      "printf 'APT::Acquire::Retries \"10\";\n' | sudo tee /etc/apt/apt.conf.d/80retries > /dev/null",
      "printf 'APT::Get::Assume-Yes \"true\";\n' | sudo tee /etc/apt/apt.conf.d/90forceyes > /dev/null",
      "printf 'DPkg::Lock::Timeout \"30\";\n' | sudo tee /etc/apt/apt.conf.d/85timeout > /dev/null",
      "echo 'DEBIAN_FRONTEND=noninteractive' | sudo tee /etc/environment > /dev/null",
      # Noble's AppArmor denies unprivileged user namespaces to any binary
      # without a profile allowing them, which breaks Chrome's sandbox
      # (puppeteer: "No usable sandbox!") and anything else using userns.
      # GitHub's hosted ubuntu-24.04 images lift the restriction the same way.
      "echo 'kernel.apparmor_restrict_unprivileged_userns = 0' | sudo tee /etc/sysctl.d/99-unprivileged-userns.conf > /dev/null",
      "sudo systemctl stop apt-daily.timer",
      "sudo systemctl disable apt-daily.timer",
      "sudo systemctl disable apt-daily.service",
      "sudo systemctl stop apt-daily-upgrade.timer",
      "sudo systemctl disable apt-daily-upgrade.timer",
      "sudo systemctl disable apt-daily-upgrade.service",
      "printf 'APT::Get::Assume-Yes \"true\";\n' | sudo tee /etc/apt/apt.conf.d/90forceyes > /dev/null",
      "sudo apt-get -y update",
      "sudo apt-get -y install ca-certificates curl gnupg lsb-release",
      "sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg | sudo gpg --dearmor -o /usr/share/keyrings/docker-archive-keyring.gpg",
      "echo deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/docker-archive-keyring.gpg] https://download.docker.com/linux/ubuntu $(lsb_release -cs) stable | sudo tee /etc/apt/sources.list.d/docker.list > /dev/null",
      "sudo add-apt-repository --yes ppa:git-core/ppa",
      "sudo add-apt-repository --yes ppa:deadsnakes/ppa",
      "sudo apt-get -y update",
      "sudo apt-get -y install docker-ce docker-ce-cli containerd.io jq git unzip build-essential cmake python3-dev python3-pip python3-setuptools postgresql-client autoconf automake binutils bzip2 coreutils dnsutils gnupg2 haveged iproute2 imagemagick iputils-ping jq libc++-dev libcurl4t64 libgbm-dev libgsl-dev libgtk-3-0t64 libmagic-dev libsqlite3-dev libtool libssl-dev lz4 net-tools netcat-openbsd p7zip-full p7zip-rar parallel rsync shellcheck sqlite3 unzip xz-utils zip chromium-browser libsodium-dev pkg-config watchman",
      "sudo apt-get install -y --no-install-recommends python3.9-dev python3.9-venv python3.9-distutils",
      # Needed for vector database compilation
      "sudo apt-get -y install --no-install-recommends libsnappy-dev libgflags-dev llvm-dev libclang-dev clang zlib1g-dev libbz2-dev liblz4-dev libzstd-dev",
      "sudo bash /tmp/install-librocksdb.sh",
      "sudo systemctl enable containerd.service",
      "echo '{\"registry-mirrors\": [\"https://mirror.gcr.io/\"]}' | sudo tee /etc/docker/daemon.json",
      "sudo service docker restart",
      "sudo docker info | grep 'Registry Mirrors:' -A 1 | grep -q 'https://mirror.gcr.io/' || (echo 'Mirror not found in docker info' && exit 1)",
      # Pre-populate the Docker layer cache with the database images CI jobs
      # start as service containers. The runner still pulls service images on
      # every job; with the layers present that pull only checks the manifest,
      # and a moved tag or digest downloads just the changed layers.
      "sudo docker pull public.ecr.aws/docker/library/postgres:16",
      "sudo docker pull public.ecr.aws/docker/library/mysql:8.4.1-oracle@sha256:a7dc4a4e07a9c5d53c0cf36b5b4e8a1b3bb677cb0d544256a0581114a93ddf0f",
      "sudo usermod -a -G docker ${var.runner_username}",
      "sudo curl -f https://s3.amazonaws.com/amazoncloudwatch-agent/ubuntu/arm64/latest/amazon-cloudwatch-agent.deb -o amazon-cloudwatch-agent.deb",
      "sudo dpkg -i amazon-cloudwatch-agent.deb",
      "sudo systemctl restart amazon-cloudwatch-agent",
      "sudo curl -f https://awscli.amazonaws.com/awscli-exe-linux-aarch64.zip -o awscliv2.zip",
      "unzip awscliv2.zip",
      "sudo ./aws/install",
    ], var.custom_shell_commands)
  }

  provisioner "file" {
    content = templatefile("../install-runner.sh", {
      install_runner = templatefile("../../modules/runners/templates/install-runner.sh", {
        ARM_PATCH                       = ""
        S3_LOCATION_RUNNER_DISTRIBUTION = ""
        RUNNER_ARCHITECTURE             = "arm64"
      })
    })
    destination = "/tmp/install-runner.sh"
  }

  provisioner "shell" {
    environment_vars = [
      "RUNNER_TARBALL_URL=https://github.com/actions/runner/releases/download/v${local.runner_version}/actions-runner-linux-arm64-${local.runner_version}.tar.gz"
    ]
    inline = [
      "sudo chmod +x /tmp/install-runner.sh",
      "echo ${var.runner_username} | tee -a /tmp/install-user.txt",
      "sudo RUNNER_ARCHITECTURE=arm64 RUNNER_TARBALL_URL=$RUNNER_TARBALL_URL /tmp/install-runner.sh",
      "echo ImageOS=ubuntu24 | tee -a /opt/actions-runner/.env"
    ]
  }

  provisioner "file" {
    content = templatefile("../start-runner.sh", {
      start_runner = templatefile("../../modules/runners/templates/start-runner.sh", { metadata_tags = "enabled" })
    })
    destination = "/tmp/start-runner.sh"
  }

  provisioner "file" {
    content     = file("${path.root}/../actions-runner-bootstrap.service")
    destination = "/tmp/actions-runner-bootstrap.service"
  }

  provisioner "file" {
    content     = data.http.convex_rust_toolchain.body
    destination = "/tmp/rust-toolchain.toml"
  }
  provisioner "file" {
    source      = "${path.root}/../install-rust.py"
    destination = "/tmp/install-rust.py"
  }

  provisioner "shell" {
    inline = [
      "sudo install -o root -g root -m 0755 /tmp/start-runner.sh /usr/local/bin/start-runner.sh",
      "rm -f /tmp/start-runner.sh",
      "sudo install -o root -g root -m 0644 /tmp/actions-runner-bootstrap.service /etc/systemd/system/actions-runner-bootstrap.service",
      "rm -f /tmp/actions-runner-bootstrap.service",
      "sudo systemctl daemon-reload",
      "sudo systemctl enable actions-runner-bootstrap.service",
      "python3 /tmp/install-rust.py /tmp/rust-toolchain.toml",
      "rm -f /tmp/install-rust.py /tmp/rust-toolchain.toml",
      "~/.cargo/bin/rustup target list --installed"
    ]
  }

  # Puppeteer needs a real browser and no linux-arm64 build exists through its
  # normal channels: Chrome for Testing has no linux-arm64 releases, the
  # chromium-beta PPA (once used on the x64 image) only published amd64, and
  # apt's chromium-browser on noble is a snap stub. Playwright's CDN hosts a
  # stock linux-arm64 chromium, fetchable with plain curl. This whole block
  # can be dropped if Chrome for Testing ever ships linux-arm64.
  # Revision 1234 = Chromium 151, playwright main's pin as of 2026-07 (to
  # bump: read the chromium revision from browsers.json at the new playwright
  # tag). Keep the revision >= 1234: revision 1194 (Chromium 141) livelocks
  # the NetworkService IO thread on loopback preconnects via the
  # HappyEyeballsV3 stream pool, which playwright's non-official builds enable
  # through chromium's field-trial testing config — the intermittent CI
  # "Navigation timeout" wedge in convex's smoke tutorial tests (2/2 clean
  # A/B dispatches on 1234 vs first-round wedges on 1194, 2026-07-21, convex
  # branch gautam/debug-vite-wedge). The runner's .env export makes
  # PUPPETEER_EXECUTABLE_PATH part of every job's environment (same mechanism
  # as ImageOS above), which puppeteer.launch() reads directly. The apt list
  # is playwright's install-deps set for chromium on ubuntu24.04
  # (nativeDeps.ts).
  provisioner "shell" {
    inline = [
      "sudo apt-get -y install --no-install-recommends libasound2t64 libatk-bridge2.0-0t64 libatk1.0-0t64 libatspi2.0-0t64 libcairo2 libcups2t64 libdbus-1-3 libdrm2 libgbm1 libglib2.0-0t64 libnspr4 libnss3 libpango-1.0-0 libwayland-client0 libx11-6 libxcb1 libxcomposite1 libxdamage1 libxext6 libxfixes3 libxkbcommon0 libxrandr2 fonts-liberation",
      "curl -fsSL -o /tmp/chromium.zip https://cdn.playwright.dev/builds/chromium/1234/chromium-linux-arm64.zip",
      "sudo unzip -q /tmp/chromium.zip -d /opt/chromium && rm /tmp/chromium.zip",
      "sudo chmod -R a+rX /opt/chromium",
      "/opt/chromium/chrome-linux/chrome --version",
      "echo PUPPETEER_EXECUTABLE_PATH=/opt/chromium/chrome-linux/chrome | tee -a /opt/actions-runner/.env"
    ]
  }

  provisioner "shell" {
    inline = [
      "df -h /",
    ]
  }

  post-processor "manifest" {
    output     = "manifest.json"
    strip_path = true
  }
}
