# The addresses and the names were made by hand long before this stack.

import {
  for_each = local.seeds
  to       = aws_eip.seed[each.key]
  id       = "${each.value.allocation}@${each.value.region}"
}

import {
  for_each = local.seeds
  to       = aws_route53_record.seed[each.key]
  id       = "${data.aws_route53_zone.networks.zone_id}_${each.key}.mainnet.networks.dash.org_A"
}
