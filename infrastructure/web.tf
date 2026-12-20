# =====================================================================
# Frontend: S3 (private) + CloudFront, with the API on the SAME origin.
#
# THE CENTRAL DECISION HERE: /api/* is a cache behavior on this same
# distribution rather than a separate domain. The browser therefore makes
# SAME-ORIGIN requests and CORS never enters the picture -- no preflight,
# no Access-Control headers, no origin allowlist to keep in sync with
# wherever the site happens to be deployed.
#
# It also means the frontend needs no build-time configuration at all:
# `src/api/client.ts` already defaults to `/api`, and the Vite dev proxy
# already strips that prefix. A CloudFront Function does the identical
# strip in production, so dev and prod are structurally the same and
# VITE_API_BASE stays unset.
#
# The bucket is private. CloudFront reaches it through Origin Access
# Control, so there is no public bucket, no website endpoint, and no way
# to bypass CloudFront to read objects directly.
# =====================================================================

resource "aws_s3_bucket" "web" {
  bucket = "dip-web-${data.aws_caller_identity.current.account_id}"
}

resource "aws_s3_bucket_public_access_block" "web" {
  bucket                  = aws_s3_bucket.web.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "web" {
  bucket = aws_s3_bucket.web.id
  rule {
    apply_server_side_encryption_by_default { sse_algorithm = "AES256" }
  }
}

resource "aws_cloudfront_origin_access_control" "web" {
  name                              = "dip-web-oac"
  origin_access_control_origin_type = "s3"
  signing_behavior                  = "always"
  signing_protocol                  = "sigv4"
}

# --- edge functions --------------------------------------------------

# Client-side routing: /rankings and /counties/01001 are React Router
# paths, not S3 objects. They must serve the app shell.
#
# WHY A FUNCTION RATHER THAN custom_error_response: a custom error
# response is DISTRIBUTION-WIDE. Mapping 404 -> /index.html with a 200
# would also rewrite genuine API 404s and 422s into the HTML shell with a
# success status, which would silently break the frontend's error
# handling. Rewriting at the edge keeps the two behaviors independent.
#
# The extension test matters: a request for a missing asset (a stale
# hashed chunk after a bad deploy) should 404 honestly rather than be
# masked as the app shell, which would surface as a confusing MIME-type
# error in the browser console instead of an obvious missing file.
resource "aws_cloudfront_function" "spa_router" {
  name    = "dip-spa-router"
  runtime = "cloudfront-js-2.0"
  publish = true
  comment = "Serve the SPA shell for extensionless paths"
  code    = <<-JS
    function handler(event) {
      var request = event.request;
      var uri = request.uri;
      var last = uri.substring(uri.lastIndexOf('/') + 1);
      if (last.indexOf('.') === -1) {
        request.uri = '/index.html';
      }
      return request;
    }
  JS
}

# Strip the /api prefix before the request reaches API Gateway, which is
# exactly what vite.config.ts's dev proxy rewrite does locally.
resource "aws_cloudfront_function" "api_strip_prefix" {
  name    = "dip-api-strip-prefix"
  runtime = "cloudfront-js-2.0"
  publish = true
  comment = "Strip /api so paths match the FastAPI routes"
  code    = <<-JS
    function handler(event) {
      var request = event.request;
      if (request.uri.indexOf('/api') === 0) {
        request.uri = request.uri.substring(4) || '/';
      }
      return request;
    }
  JS
}

# --- cache policy for the API ----------------------------------------

# The dataset is rebuilt monthly and every endpoint is read-only, so API
# responses are genuinely cacheable. This is the biggest single lever in
# the whole stack: a cached response never reaches Lambda, so it costs
# nothing, returns in tens of milliseconds, and -- most usefully -- makes
# cold starts stop mattering for most visitors.
#
# Query strings MUST be in the cache key. Every endpoint is driven by
# them, so omitting them would serve /rankings?metric=damage in answer to
# ?metric=deaths.
#
# One day, set HERE and not as a Cache-Control header from the API. The
# API sends none, so CloudFront applies default_ttl and browsers cache
# nothing -- which matters because a CloudFront copy can be invalidated
# and a copy in a visitor's browser cannot.
#
# Freshness does not come from the TTL. /api/* is invalidated whenever
# what the API returns can change: after every API deploy (deploy.yml)
# and after every data promotion (promote-instance.sh, swap.sh). The TTL
# is only the bound on how stale things get if one of those is missed.
# The data changes monthly, so a day costs almost nothing in misses.
resource "aws_cloudfront_cache_policy" "api" {
  name        = "dip-api-cache"
  min_ttl     = 0
  default_ttl = 86400
  max_ttl     = 86400

  parameters_in_cache_key_and_forwarded_to_origin {
    enable_accept_encoding_gzip   = true
    enable_accept_encoding_brotli = true
    cookies_config { cookie_behavior = "none" }
    headers_config { header_behavior = "none" }
    query_strings_config { query_string_behavior = "all" }
  }
}

data "aws_cloudfront_cache_policy" "optimized" { name = "Managed-CachingOptimized" }
data "aws_cloudfront_cache_policy" "disabled" { name = "Managed-CachingDisabled" }
data "aws_cloudfront_origin_request_policy" "all_except_host" {
  name = "Managed-AllViewerExceptHostHeader"
}
data "aws_cloudfront_response_headers_policy" "security" {
  name = "Managed-SecurityHeadersPolicy"
}

# --- distribution ----------------------------------------------------

resource "aws_cloudfront_distribution" "web" {
  enabled             = true
  comment             = "dip frontend + api"
  default_root_object = "index.html"
  # US/Canada/Europe only. The cheapest tier, and this is a portfolio
  # site; raising it later is a one-line change with no downtime.
  price_class = "PriceClass_100"

  origin {
    origin_id                = "s3-web"
    domain_name              = aws_s3_bucket.web.bucket_regional_domain_name
    origin_access_control_id = aws_cloudfront_origin_access_control.web.id
  }

  origin {
    origin_id   = "apigw"
    domain_name = replace(aws_apigatewayv2_api.api.api_endpoint, "https://", "")
    custom_origin_config {
      origin_protocol_policy = "https-only"
      http_port              = 80
      https_port             = 443
      origin_ssl_protocols   = ["TLSv1.2"]
    }
  }

  # /api/health is deliberately UNCACHED and listed first. A health check
  # that can return a 5-minute-old "ok" is not a health check -- it would
  # report a database outage as healthy for as long as the TTL lasts.
  ordered_cache_behavior {
    path_pattern             = "/api/health"
    target_origin_id         = "apigw"
    viewer_protocol_policy   = "redirect-to-https"
    allowed_methods          = ["GET", "HEAD"]
    cached_methods           = ["GET", "HEAD"]
    cache_policy_id          = data.aws_cloudfront_cache_policy.disabled.id
    origin_request_policy_id = data.aws_cloudfront_origin_request_policy.all_except_host.id

    function_association {
      event_type   = "viewer-request"
      function_arn = aws_cloudfront_function.api_strip_prefix.arn
    }
  }

  ordered_cache_behavior {
    path_pattern     = "/api/*"
    target_origin_id = "apigw"
    # The API is read-only. Refusing write verbs at the edge means a
    # POST never reaches Lambda at all -- a real boundary, not just a
    # tidier config.
    allowed_methods          = ["GET", "HEAD", "OPTIONS"]
    cached_methods           = ["GET", "HEAD"]
    viewer_protocol_policy   = "redirect-to-https"
    compress                 = true
    cache_policy_id          = aws_cloudfront_cache_policy.api.id
    origin_request_policy_id = data.aws_cloudfront_origin_request_policy.all_except_host.id

    function_association {
      event_type   = "viewer-request"
      function_arn = aws_cloudfront_function.api_strip_prefix.arn
    }
  }

  default_cache_behavior {
    target_origin_id           = "s3-web"
    viewer_protocol_policy     = "redirect-to-https"
    allowed_methods            = ["GET", "HEAD"]
    cached_methods             = ["GET", "HEAD"]
    compress                   = true
    cache_policy_id            = data.aws_cloudfront_cache_policy.optimized.id
    response_headers_policy_id = data.aws_cloudfront_response_headers_policy.security.id

    function_association {
      event_type   = "viewer-request"
      function_arn = aws_cloudfront_function.spa_router.arn
    }
  }

  restrictions {
    geo_restriction { restriction_type = "none" }
  }

  viewer_certificate {
    cloudfront_default_certificate = true
  }
}

# Grant read to this distribution only. The SourceArn condition is what
# stops any other CloudFront distribution, in this account or anyone
# else's, from using its own OAC to read this bucket.
data "aws_iam_policy_document" "web" {
  statement {
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.web.arn}/*"]
    principals {
      type        = "Service"
      identifiers = ["cloudfront.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "AWS:SourceArn"
      values   = [aws_cloudfront_distribution.web.arn]
    }
  }
}

resource "aws_s3_bucket_policy" "web" {
  bucket = aws_s3_bucket.web.id
  policy = data.aws_iam_policy_document.web.json
}
