# The user `infraclaw-aws-watch`: a program outside AWS that reads what
# happens in the account and what it costs, so that a stolen credential is
# noticed in minutes and not on the bill (December 2026). Reading only.
#
#   - CloudTrail's event history: who called what, from where. It holds no
#     secret values: AWS leaves them out of the events it records.
#   - The list of regions, so that a region enabled later is read too.
#   - One role in the Organization's management account (103738324493), for
#     the same two reads there and for Cost Explorer, which shows the costs
#     of every account of the Organization only from there. That role is
#     not in this repository, which manages dashdev only; it is made by
#     hand (README, "Rebuild from nothing", 2) and trusts this user alone.
data "aws_iam_policy_document" "aws_watch" {
  statement {
    sid = "ReadActivity"
    actions = [
      "cloudtrail:LookupEvents",
      "ec2:DescribeRegions",
    ]
    # Neither call can be limited to a resource.
    resources = ["*"]
  }

  statement {
    sid       = "ReadTheManagementAccount"
    actions   = ["sts:AssumeRole"]
    resources = ["arn:aws:iam::103738324493:role/infraclaw-aws-watch"]
  }
}

resource "aws_iam_policy" "aws_watch" {
  name        = "infraclaw-aws-watch"
  description = "Read CloudTrail's event history, and assume the read-only role of the same name in the management account"
  policy      = data.aws_iam_policy_document.aws_watch.json
}

resource "aws_iam_user_policy_attachment" "aws_watch" {
  user       = aws_iam_user.this["infraclaw-aws-watch"].name
  policy_arn = aws_iam_policy.aws_watch.arn
}
