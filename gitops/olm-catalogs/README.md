# Extra OLM CatalogSources

Extension directory for additional `CatalogSource` manifests beyond the default
`olm/operatorhubio-catalog`. Add a `CatalogSource` YAML here and list it in
`kustomization.yaml`; if the catalog registry requires authentication, inject an
out-of-band pull Secret into namespace `olm` and reference it via `spec.secrets`.
