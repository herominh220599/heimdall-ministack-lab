# Where this lab keeps its Terraform state (on the server, outside every git checkout).
# Used with:  terraform init -backend-config=lab.backend.hcl
path = "/var/lib/heimdall-lab/terraform.tfstate"
