provider "aws" {
  region = "us-west-2"

  default_tags {
    tags = local.tags
  }

  # Written by the converge script, not managed here.
  ignore_tags {
    keys = ["last-converged"]
  }
}

# Shared resources are created by sedemo-infra-iac and looked up by name.
data "aws_vpc" "primary" {
  tags = {
    Name = "sedemo-primary-vpc"
  }
}

data "aws_subnets" "private" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.primary.id]
  }

  tags = {
    "kubernetes.io/role/internal-elb" = "1"
  }
}

data "aws_security_group" "vm" {
  name   = "sedemo-deploy-anywhere-vm"
  vpc_id = data.aws_vpc.primary.id
}

data "aws_iam_instance_profile" "vm" {
  name = "sedemo-deploy-anywhere-vm-instance"
}

data "aws_route53_zone" "private" {
  name         = "deploy-anywhere-vm.internal"
  private_zone = true
}

# A changed ami_id (a base-image promotion) replaces every VM in the stage. The
# converge script applies with -target one VM at a time, so a stage rolls VM by VM.
resource "aws_instance" "vm" {
  for_each = local.stage_vms

  ami                         = var.ami_id
  instance_type               = var.instance_type
  subnet_id                   = sort(data.aws_subnets.private.ids)[each.value]
  vpc_security_group_ids      = [data.aws_security_group.vm.id]
  iam_instance_profile        = data.aws_iam_instance_profile.vm.name
  associate_public_ip_address = false

  metadata_options {
    http_tokens = "required"
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = 8
    encrypted   = true
  }

  tags = merge(local.tags, { Name = "deploy-anywhere-vm-${each.key}" })

  # Provider default_tags do not reach volumes, and the GitHub role requires
  # the demo tag on them at launch.
  volume_tags = merge(local.tags, { Name = "deploy-anywhere-vm-${each.key}" })

  lifecycle {
    ignore_changes = [subnet_id]
  }
}

resource "aws_route53_record" "vm" {
  for_each = local.stage_vms

  zone_id = data.aws_route53_zone.private.zone_id
  name    = "${each.key}.deploy-anywhere-vm.internal"
  type    = "A"
  ttl     = 30
  records = [aws_instance.vm[each.key].private_ip]
}
