# What is deployed. Committed on purpose: these are git SHAs, not
# secrets, and they are the one input CI needs in order to plan the same
# stack a local apply plans. Loaded automatically by the .auto.tfvars
# suffix, so no -var-file flag anywhere.
#
# api_image_tag no longer moves the live function -- deploys go through
# lambda:UpdateFunctionCode and api.tf ignores image_uri -- but it still
# seeds the function on a from-scratch apply, so it should name an image
# that exists and works.
api_image_tag = "76526c2-dirty-20261218112044"

# This one DOES move the live task. The ECS task definition pins it, so
# changing this line and applying is what promotes a new pipeline image.
# Deliberately a deliberate step: the pipeline is the only component that
# can destroy data, and it runs unattended once a month.
pipeline_image_tag = "ffc146e"
