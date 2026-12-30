# Plan-only tests with a mocked provider: no AWS call, no credentials, no state.
# scripts/test_aws_converge_stub.sh runs this file again on a temporary copy with
# two prod-east VMs, where it rewrites the expected prod-east list below.
mock_provider "aws" {}

override_data {
  target = data.aws_subnets.private
  values = {
    ids = ["subnet-0bbbbbbbbbbbbbbbb", "subnet-0aaaaaaaaaaaaaaaa"]
  }
}

variables {
  stage  = "dev"
  ami_id = "ami-0123456789abcdef0"
}

run "rejects_unknown_stage" {
  command = plan

  variables {
    stage = "bogus"
  }

  expect_failures = [var.stage]
}

run "rejects_removed_stage_sit" {
  command = plan

  variables {
    stage = "sit"
  }

  expect_failures = [var.stage]
}

run "rejects_removed_stage_uat" {
  command = plan

  variables {
    stage = "uat"
  }

  expect_failures = [var.stage]
}

run "rejects_removed_stage_prod" {
  command = plan

  variables {
    stage = "prod"
  }

  expect_failures = [var.stage]
}

run "rejects_prod_approval" {
  command = plan

  variables {
    stage = "prod-approval"
  }

  expect_failures = [var.stage]
}

run "rejects_malformed_ami_id" {
  command = plan

  variables {
    ami_id = "9101"
  }

  expect_failures = [var.ami_id]
}

run "qa_has_one_vm" {
  command = plan

  variables {
    stage = "qa"
  }

  assert {
    condition     = output.vm_names == ["qa"]
    error_message = "vm_names must be qa."
  }
}

run "prod_west_has_one_vm" {
  command = plan

  variables {
    stage = "prod-west"
  }

  assert {
    condition     = output.vm_names == ["prod-west"]
    error_message = "vm_names must be prod-west."
  }
}

run "prod_east_vms_named_and_in_different_subnets" {
  command = plan

  variables {
    stage = "prod-east"
  }

  assert {
    condition     = output.vm_names == ["prod-east"]
    error_message = "vm_names must be the expected prod-east VMs in rollout order."
  }

  assert {
    condition     = length(distinct([for vm in aws_instance.vm : vm.subnet_id])) == length(output.vm_names)
    error_message = "subnet_id: the prod-east VMs must be in different subnets."
  }

  assert {
    condition = alltrue([for name in output.vm_names :
      aws_instance.vm[name].tags["Name"] == "deploy-anywhere-vm-${name}" &&
      aws_route53_record.vm[name].name == "${name}.deploy-anywhere-vm.internal"
    ])
    error_message = "each prod-east VM's Name tag and record must carry its short name."
  }
}

run "dev_tags" {
  command = plan

  assert {
    condition = (
      aws_instance.vm["dev"].tags["demo"] == "deploy-anywhere-vm" &&
      aws_instance.vm["dev"].tags["stage"] == "dev" &&
      aws_instance.vm["dev"].tags["Name"] == "deploy-anywhere-vm-dev"
    )
    error_message = "tags: the instance must carry demo, stage and Name."
  }

  assert {
    condition = (
      try(aws_instance.vm["dev"].volume_tags["demo"], "") == "deploy-anywhere-vm" &&
      try(aws_instance.vm["dev"].volume_tags["stage"], "") == "dev"
    )
    error_message = "volume_tags: the volumes must carry demo and stage."
  }

  assert {
    condition = local.tags == {
      demo                = "deploy-anywhere-vm"
      stage               = "dev"
      cost_center         = "sales"
      Team                = "Sales Engineering"
      iac                 = "true"
      critical_until      = "2035-12-31"
      data_classification = "low"
      purpose             = "ARAD - Akuity Reference Architecture Demo"
    }
    error_message = "local.tags must be exactly demo, stage and the six cost tags."
  }

  # Spelled out so that any extra key, such as a copied staff tag, fails here.
  assert {
    condition = join(",", sort([for k in keys(local.tags) : lower(k)])) == join(",", [
      "cost_center", "critical_until", "data_classification", "demo", "iac", "purpose", "stage", "team",
    ])
    error_message = "local.tags keys: a key is missing or extra."
  }

  assert {
    condition     = aws_instance.vm["dev"].tags == tomap(merge(local.tags, { Name = "deploy-anywhere-vm-dev" }))
    error_message = "tags must equal local.tags plus Name."
  }

  assert {
    condition     = try(aws_instance.vm["dev"].volume_tags == tomap(merge(local.tags, { Name = "deploy-anywhere-vm-dev" })), false)
    error_message = "volume_tags must equal local.tags plus Name."
  }
}

run "dev_instance_is_private" {
  command = plan

  assert {
    condition     = aws_instance.vm["dev"].instance_type == "t4g.micro"
    error_message = "instance_type must default to t4g.micro."
  }

  assert {
    condition     = aws_instance.vm["dev"].associate_public_ip_address == false
    error_message = "associate_public_ip_address must be false."
  }

  assert {
    condition     = aws_instance.vm["dev"].metadata_options[0].http_tokens == "required"
    error_message = "http_tokens must be required (IMDSv2 only)."
  }
}

run "dev_dns_record" {
  command = plan

  assert {
    condition = (
      aws_route53_record.vm["dev"].name == "dev.deploy-anywhere-vm.internal" &&
      aws_route53_record.vm["dev"].type == "A" &&
      aws_route53_record.vm["dev"].ttl == 30
    )
    error_message = "record must be dev.deploy-anywhere-vm.internal, type A, ttl 30."
  }
}
