# Read-only access to the demo app's own secret, nothing else.
path "secret/data/lab/demo" {
  capabilities = ["read"]
}
