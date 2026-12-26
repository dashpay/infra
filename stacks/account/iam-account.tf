# Settings of the account itself.

# The name in the console sign-in address: https://dashdev.signin.aws.amazon.com/console
resource "aws_iam_account_alias" "this" {
  account_alias = "dashdev"
}

# The rule for console passwords of IAM users: sixteen characters with all
# four kinds, and not one of the last 24. No expiry: a password that must
# change on a date gets a number added to it. Until December 2026 it was as
# found, eight characters and nothing else required.
#
# The rule is applied when a password is set, so a password that exists
# stays valid until it is next changed. One user has a console password
# (see iam-users.tf), with MFA.
resource "aws_iam_account_password_policy" "this" {
  minimum_password_length        = 16
  require_lowercase_characters   = true
  require_uppercase_characters   = true
  require_numbers                = true
  require_symbols                = true
  password_reuse_prevention      = 24
  allow_users_to_change_password = true
}

# Every new volume is encrypted, whatever the launch says, in the two
# regions this repository builds in. It changes nothing about a volume that
# exists (several here are unencrypted, and that cannot be changed in
# place). The key is AWS's own for EBS in each region (`alias/aws/ebs`,
# read 2026-12-26), which needs no permission beyond the launch itself.
#
# A resource here that says `encrypted = false` for a disk can no longer be
# built that way: a host rebuilt from it gets an encrypted disk, and the
# next plan would then want to replace it. Leave `encrypted` out for a disk
# that exists unencrypted (stacks/console/host.tf does).
resource "aws_ebs_encryption_by_default" "this" {
  for_each = toset(["us-west-2", "us-east-1"])

  region  = each.key
  enabled = true
}
