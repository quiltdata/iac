mock_provider "aws" {}

variables {
  zone_id        = "Z00000000000000000000"
  quilt_web_host = "data.example.com"
  lb_dns_name    = "lb.example.com"
}

run "records_for_the_stack_hosts" {
  command = plan

  assert {
    condition = toset([for record in aws_route53_record.cnames : record.name]) == toset([
      "data.example.com",
      "data-registry.example.com",
      "data-s3-proxy.example.com",
    ])
    error_message = "Without data products, the records must be for the catalog, registry and S3 proxy hosts only"
  }
}

run "record_for_the_data_products_endpoint" {
  command = plan

  variables {
    data_products = true
  }

  assert {
    condition = toset([for record in aws_route53_record.cnames : record.name]) == toset([
      "data.example.com",
      "data-registry.example.com",
      "data-s3-proxy.example.com",
      "data-dpp.example.com",
    ])
    error_message = "With data products, the records must add the data-products endpoint's host"
  }
}
