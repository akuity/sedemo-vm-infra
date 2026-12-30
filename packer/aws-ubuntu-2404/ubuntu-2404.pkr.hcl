packer {
  required_plugins {
    amazon = {
      version = "= 1.8.4"
      source  = "github.com/hashicorp/amazon"
    }
  }
}

source "amazon-ebs" "ubuntu" {
  region        = "us-west-2"
  instance_type = "t4g.small"
  ami_name      = var.template_name

  source_ami_filter {
    filters = {
      name                = "ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-arm64-server-*"
      root-device-type    = "ebs"
      virtualization-type = "hvm"
    }
    owners      = ["099720109477"] # Canonical
    most_recent = true
  }

  # The network and the instance profile belong to sedemo-infra-iac. Find them
  # by name or tag, so this repo holds no resource id.
  vpc_filter {
    filters = {
      "tag:Name" = "sedemo-primary-vpc"
    }
  }

  # A private subnet; it reaches SSM and apt through NAT.
  subnet_filter {
    filters = {
      "tag:kubernetes.io/role/internal-elb" = "1"
    }
    most_free = true
    random    = false
  }

  security_group_filter {
    filters = {
      "group-name" = "sedemo-deploy-anywhere-vm"
    }
  }

  iam_instance_profile        = "sedemo-deploy-anywhere-vm-instance"
  associate_public_ip_address = false

  # Do not set ena_support or sriov_support: they need
  # ec2:ModifyInstanceAttribute, which the GitHub role does not have.
  # Do not set imds_support, ami_description or any AMI or snapshot sharing
  # option: they need ec2:ModifyImageAttribute, which it does not have either.
  # terraform/aws-stage-vms requires IMDSv2 on each instance instead.

  # SSH runs inside an SSM tunnel, so no inbound SSH port is open. Packer makes
  # a temporary key pair (packer_*) for it and deletes the pair afterwards.
  communicator  = "ssh"
  ssh_username  = "ubuntu"
  ssh_interface = "session_manager"
  ssh_timeout   = "15m"

  # The GitHub role refuses an untagged launch. The snapshot takes the AMI's tags.
  tags            = local.tags
  run_tags        = local.tags
  run_volume_tags = local.tags
}

build {
  sources = ["source.amazon-ebs.ubuntu"]

  provisioner "shell" {
    script           = "${path.root}/scripts/provision.sh"
    environment_vars = ["BUILD_TIMESTAMP=${var.build_timestamp}"]
    execute_command  = "chmod +x {{ .Path }}; sudo env {{ .Vars }} {{ .Path }}"
  }

  # Package manifest for this image ("<package> <version>", sorted). The bake
  # workflow commits it as aws/images/packages.txt so Kargo can diff the OS
  # contents of two base images for the release ticket.
  provisioner "shell" {
    inline = ["dpkg-query -W -f='$${Package} $${Version}\\n' | LC_ALL=C sort > /tmp/packages.txt"]
  }

  provisioner "file" {
    direction   = "download"
    source      = "/tmp/packages.txt"
    destination = "${path.root}/packages.txt"
  }

  # The workflow reads the AMI id from this file.
  post-processor "manifest" {
    output = "${path.root}/manifest.json"
  }
}
