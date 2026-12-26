# A host's role must not read Parameter Store.
#
# Every host here that is reached through SSM carries AWS's managed policy
# AmazonSSMManagedInstanceCore, which the SSM agent needs for Session
# Manager and Run Command. That policy also allows `ssm:GetParameter` and
# `ssm:GetParameters` on every parameter of the account, and a SecureString
# under the default key is decrypted for whoever may read it. So root on any
# such host, or a container that can reach its role, could read every
# parameter there is, the ones that have nothing to do with the host
# included.
#
# The agent does not need them for sessions or commands. In the 90 days to
# 2026-12-26 none of the hosts' roles read a parameter (CloudTrail), while
# sessions and commands worked throughout.
#
# This is an explicit Deny beside the managed policy, not a copy of the
# managed policy without the two actions: a Deny cannot be undone by
# another policy that is attached later, and what AWS adds to its policy
# for newer agents still reaches the hosts.
#
# A host that must read a parameter of its own does not use this module as
# it is: give it the read on that one name and narrow the Deny here with a
# `not_resources`.

variable "role" {
  description = "Name of the host's role."
  type        = string
}

data "aws_iam_policy_document" "this" {
  statement {
    sid    = "NoParameterReads"
    effect = "Deny"
    actions = [
      "ssm:DescribeParameters",
      "ssm:GetParameter",
      "ssm:GetParameterHistory",
      "ssm:GetParameters",
      "ssm:GetParametersByPath",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "this" {
  name   = "no-parameter-reads"
  role   = var.role
  policy = data.aws_iam_policy_document.this.json
}
