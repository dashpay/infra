# Where the Platform Explorer's images come from: one CodeBuild project
# that builds the API, the indexer and the frontend from pinned refs of
# pshenmic/platform-explorer plus our patches, and pushes them to ECR. Its
# code is explorer-images/ in this directory. It runs the copy Terraform
# uploaded, so a change to a ref or a patch reaches it through `terraform
# apply` and no other way.
#
# Why we build them ourselves: upstream publishes no frontend image, its
# release tags lag Platform (in December 2026 the newest tag could not read
# a Platform 5.1 chain), and its indexer image is a debug build. Until this
# existed the images were built by hand on somebody's machine and lived
# only on the hosts that ran them.
#
# Nothing starts a build by itself. Start one by hand (README, "Platform
# Explorer images"); the hosts are moved to a new image by hand as well.

locals {
  explorer_images = toset(["api", "indexer", "frontend"])
}

resource "aws_ecr_repository" "explorer" {
  for_each = local.explorer_images

  name = "platform-explorer/${each.key}"

  # A tag names its inputs (explorer-images/build.sh), so it never moves.
  image_tag_mutability = "IMMUTABLE"

  image_scanning_configuration {
    scan_on_push = true
  }

  tags = local.explorer_tags
}

# Layers of a build that failed half-way.
resource "aws_ecr_lifecycle_policy" "explorer" {
  for_each = local.explorer_images

  repository = aws_ecr_repository.explorer[each.key].name

  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Untagged images go after 14 days"
      selection = {
        tagStatus   = "untagged"
        countType   = "sinceImagePushed"
        countUnit   = "days"
        countNumber = 14
      }
      action = { type = "expire" }
    }]
  })
}

# --- The build's code -------------------------------------------------------

data "archive_file" "explorer_images" {
  type             = "zip"
  source_dir       = "${path.module}/explorer-images"
  output_path      = "${path.module}/.terraform/explorer-images.zip"
  output_file_mode = "0644"
}

# A bucket of its own for the build's code, which nothing but Terraform
# writes: no host and no job has a permission on it but the build's read.
# It is versioned, and the project below names the version it runs, so an
# object changed behind Terraform's back is not what gets built. (Until
# December 2026 the code lay under build/ in the hosts' dump bucket, which
# the hosts could write.)
resource "aws_s3_bucket" "explorer_build" {
  bucket = "dash-platform-explorer-build-${data.aws_caller_identity.current.account_id}"

  tags = local.explorer_tags
}

resource "aws_s3_bucket_versioning" "explorer_build" {
  bucket = aws_s3_bucket.explorer_build.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_public_access_block" "explorer_build" {
  bucket = aws_s3_bucket.explorer_build.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "explorer_build" {
  bucket = aws_s3_bucket.explorer_build.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# The object's name carries the hash of its content, so the project below
# changes whenever the code does.
resource "aws_s3_object" "explorer_images" {
  bucket      = aws_s3_bucket.explorer_build.id
  key         = "explorer-images-${data.archive_file.explorer_images.output_sha256}.zip"
  source      = data.archive_file.explorer_images.output_path
  source_hash = data.archive_file.explorer_images.output_base64sha256

  # The version id is only there once versioning is on.
  depends_on = [aws_s3_bucket_versioning.explorer_build]
}

# --- The build --------------------------------------------------------------

resource "aws_cloudwatch_log_group" "explorer_images" {
  name              = "/aws/codebuild/platform-explorer-images"
  retention_in_days = 90

  tags = local.explorer_tags
}

data "aws_iam_policy_document" "explorer_images_trust" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["codebuild.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

data "aws_iam_policy_document" "explorer_images" {
  statement {
    sid       = "WriteItsLog"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.explorer_images.arn}:*"]
  }

  statement {
    sid       = "ReadItsOwnCode"
    actions   = ["s3:GetObject", "s3:GetObjectVersion"]
    resources = ["${aws_s3_bucket.explorer_build.arn}/*"]
  }

  # A login to the registry cannot be limited to a repository.
  statement {
    sid       = "LogInToTheRegistry"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
    sid = "PushTheThreeImages"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:CompleteLayerUpload",
      "ecr:DescribeImages",
      "ecr:GetDownloadUrlForLayer",
      "ecr:InitiateLayerUpload",
      "ecr:PutImage",
      "ecr:UploadLayerPart",
    ]
    resources = [for r in aws_ecr_repository.explorer : r.arn]
  }
}

resource "aws_iam_role" "explorer_images" {
  name               = "platform-explorer-images"
  description        = "The CodeBuild job that builds the Platform Explorer's images"
  assume_role_policy = data.aws_iam_policy_document.explorer_images_trust.json

  tags = local.explorer_tags
}

resource "aws_iam_role_policy" "explorer_images" {
  name   = "build-and-push"
  role   = aws_iam_role.explorer_images.id
  policy = data.aws_iam_policy_document.explorer_images.json
}

resource "aws_codebuild_project" "explorer_images" {
  name         = "platform-explorer-images"
  description  = "Builds the Platform Explorer's images and pushes them to ECR (stacks/network-services in dashpay/infra)"
  service_role = aws_iam_role.explorer_images.arn

  # Nine minutes for all four images on 2026-12-09, on this size of
  # machine. The API's build waits ten minutes between attempts when its
  # download from GitHub is refused, twice at most.
  build_timeout = 60

  concurrent_build_limit = 1

  # The exact version Terraform uploaded, not whatever the key holds.
  source_version = aws_s3_object.explorer_images.version_id

  source {
    type     = "S3"
    location = "${aws_s3_bucket.explorer_build.id}/${aws_s3_object.explorer_images.key}"

    buildspec = <<-YAML
      version: 0.2
      phases:
        build:
          commands:
            - docker version --format '{{.Server.Version}}' && git --version && aws --version
            - bash build.sh
    YAML
  }

  artifacts {
    type = "NO_ARTIFACTS"
  }

  environment {
    type         = "LINUX_CONTAINER"
    compute_type = "BUILD_GENERAL1_LARGE"
    image        = "aws/codebuild/standard:7.0"

    # Docker builds need it.
    privileged_mode = true

    environment_variable {
      name  = "REGISTRY"
      value = "${data.aws_caller_identity.current.account_id}.dkr.ecr.us-west-2.amazonaws.com"
    }
  }

  logs_config {
    cloudwatch_logs {
      group_name = aws_cloudwatch_log_group.explorer_images.name
    }
  }

  tags = local.explorer_tags
}

# --- The hosts pull ---------------------------------------------------------

# The shared role's own, unchanged and unused, for one step (explorer.tf
# says why and when it goes).
resource "aws_iam_role_policy" "explorer_pull" {
  name = "pull-explorer-images"
  role = aws_iam_role.explorer.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "ecr:GetAuthorizationToken"
        Resource = "*"
      },
      {
        Effect = "Allow"
        Action = [
          "ecr:BatchCheckLayerAvailability",
          "ecr:BatchGetImage",
          "ecr:GetDownloadUrlForLayer",
        ]
        Resource = [for r in aws_ecr_repository.explorer : r.arn]
      },
    ]
  })
}

resource "aws_iam_role_policy" "explorer_host_pull" {
  for_each = local.explorers

  name = "pull-explorer-images"
  role = aws_iam_role.explorer_host[each.key].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "ecr:GetAuthorizationToken"
        Resource = "*"
      },
      {
        Effect = "Allow"
        Action = [
          "ecr:BatchCheckLayerAvailability",
          "ecr:BatchGetImage",
          "ecr:GetDownloadUrlForLayer",
        ]
        Resource = [for r in aws_ecr_repository.explorer : r.arn]
      },
    ]
  })
}

output "explorer_images" {
  description = "The image pipeline: the project to start, and the repositories it fills."
  value = {
    project      = aws_codebuild_project.explorer_images.name
    log_group    = aws_cloudwatch_log_group.explorer_images.name
    repositories = { for name, r in aws_ecr_repository.explorer : name => r.repository_url }
  }
}
