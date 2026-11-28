# Shared config for the chaos runner. Each environment includes this and overrides what differs.
# The production flag comes from account.hcl, so it is tied to the AWS account, not to whoever
# runs the pipeline.

locals {
  account = read_terragrunt_config(find_in_parent_folders("account.hcl"))
  region  = read_terragrunt_config(find_in_parent_folders("region.hcl"))

  env        = local.account.locals.environment
  production = local.account.locals.production
  aws_region = local.region.locals.aws_region

  eks_cluster = "${local.env}-eks"

  # Coralogix application names for this environment - adjust to your naming.
  cx_app_eks = "${local.env}-eks"
  cx_app_rum = "${local.env}-web-rum"
}

terraform {
  # Pin to a tag of wherever you keep the module.
  source = "git::git@github.com:your-org/terraform-modules.git//modules/fis-coralogix-chaos?ref=v0.1.0"
}

inputs = {
  name       = "${local.env}-platform"
  production = local.production

  coralogix_domain = "eu2.coralogix.com"

  eks_access_entries = {
    main = { cluster_name = local.eks_cluster }
  }

  ##########################################################################
  # Experiments - keys are what you pass to the state machine
  ##########################################################################
  experiments = {
    # Black-hole all traffic in and out of the tagged subnets in one AZ.
    az-a-connectivity = {
      description = "Network disruption of all tagged subnets in ${local.aws_region}a"
      actions = {
        disrupt-az-a = {
          action_id  = "aws:network:disrupt-connectivity"
          parameters = { duration = "PT10M", scope = "all" }
          targets    = { Subnets = "az-a-subnets" }
        }
      }
      targets = {
        az-a-subnets = {
          resource_type = "aws:ec2:subnet"
          resource_tags = { "chaos:eligible" = "true" }
          filters       = [{ path = "AvailabilityZone", values = ["${local.aws_region}a"] }]
        }
      }
    }

    # Kill half the checkout pods.
    eks-checkout-pod-delete = {
      description = "Delete 50% of checkout pods"
      actions = {
        delete-pods = {
          action_id  = "aws:eks:pod-delete"
          parameters = { kubernetesServiceAccount = "fis-experiment" }
          targets    = { Pods = "checkout-pods" }
        }
      }
      targets = {
        checkout-pods = {
          resource_type  = "aws:eks:pod"
          selection_mode = "PERCENT(50)"
          parameters = {
            clusterIdentifier = local.eks_cluster
            namespace         = "checkout"
            selectorType      = "labelSelector"
            selectorValue     = "app=checkout"
          }
        }
      }
    }

    # Add 300 ms latency to the catalog pods for 5 minutes.
    eks-catalog-latency = {
      description = "300ms network latency on catalog pods"
      actions = {
        add-latency = {
          action_id = "aws:eks:pod-network-latency"
          parameters = {
            kubernetesServiceAccount = "fis-experiment"
            duration                 = "PT5M"
            delayMilliseconds        = "300"
          }
          targets = { Pods = "catalog-pods" }
        }
      }
      targets = {
        catalog-pods = {
          resource_type  = "aws:eks:pod"
          selection_mode = "ALL"
          parameters = {
            clusterIdentifier = local.eks_cluster
            namespace         = "catalog"
            selectorType      = "labelSelector"
            selectorValue     = "app=catalog"
          }
        }
      }
    }

    # Terminate a third of the instances in tagged node groups.
    eks-node-loss = {
      description = "Terminate 34% of nodes in tagged node groups"
      actions = {
        terminate-nodes = {
          action_id  = "aws:eks:terminate-nodegroup-instances"
          parameters = { instanceTerminationPercentage = "34" }
          targets    = { Nodegroups = "app-nodegroups" }
        }
      }
      targets = {
        app-nodegroups = {
          resource_type = "aws:eks:nodegroup"
          resource_tags = { "chaos:eligible" = "true" }
        }
      }
    }
  }

  ##########################################################################
  # Signals the guard watches (error ratio per group, 0-1)
  # Field names below are examples - match them to your log/metric schema.
  ##########################################################################
  signals = [
    {
      # Preferred if your services/ingress export request metrics to Coralogix.
      name     = "eks-http-5xx"
      kind     = "promql"
      group_by = "service"
      query    = <<-EOT
        sum by (service) (rate(http_server_requests_seconds_count{namespace!~"kube-.*",status=~"5.."}[$__range]))
        /
        sum by (service) (rate(http_server_requests_seconds_count{namespace!~"kube-.*"}[$__range]))
      EOT
    },
    {
      # Log-based error ratio per microservice (Coralogix subsystem).
      name     = "eks-error-logs"
      kind     = "dataprime"
      group_by = "service"
      query    = <<-EOT
        source logs
        | filter $l.applicationname == '${local.cx_app_eks}'
        | groupby $l.subsystemname as service aggregate
            count() as total,
            count_if($m.severity == ERROR || $m.severity == CRITICAL) as errors
        | filter total >= 50
        | create ratio from errors / total
      EOT
      floor      = 0.02
      multiplier = 3
    },
    {
      # Frontend errors from Coralogix RUM, per page. Slower and noisier: wider tolerance.
      name     = "rum-errors"
      kind     = "dataprime"
      group_by = "page"
      query    = <<-EOT
        source logs
        | filter $l.applicationname == '${local.cx_app_rum}'
        | groupby $d.cx_rum.page_context.page_fragments as page aggregate
            count() as total,
            count_if($d.cx_rum.event_context.type == 'error') as errors
        | filter total >= 30
        | create ratio from errors / total
      EOT
      floor       = 0.05
      multiplier  = 4
      consecutive = 3
    },
  ]

  ##########################################################################
  # Report breakdowns: which endpoints failed (full detail in observe mode)
  ##########################################################################
  report_queries = [
    {
      name     = "eks-endpoints"
      kind     = "dataprime"
      group_by = "endpoint"
      query    = <<-EOT
        source logs
        | filter $l.applicationname == '${local.cx_app_eks}' && $d.http.route != null
        | groupby $l.subsystemname as service, $d.http.route as route aggregate
            count() as total,
            count_if($d.http.status_code:num >= 500) as errors
        | filter total >= 20
        | create ratio from errors / total
        | create endpoint from concat(service, ' ', route)
      EOT
    },
    {
      name     = "rum-failed-api-calls"
      kind     = "dataprime"
      group_by = "url"
      query    = <<-EOT
        source logs
        | filter $l.applicationname == '${local.cx_app_rum}' && $d.cx_rum.event_context.type == 'network-request'
        | groupby $d.cx_rum.network_request_context.url as url aggregate
            count() as total,
            count_if($d.cx_rum.network_request_context.status_code:num >= 500) as errors
        | filter total >= 10
        | create ratio from errors / total
      EOT
    },
  ]
}
