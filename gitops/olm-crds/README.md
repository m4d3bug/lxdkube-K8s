# OLM CRDs

Installs the 8 `operators.coreos.com` CRDs from upstream OLM `v0.46.0`.
Applied with `ServerSideApply=true` (the `clusterserviceversions` CRD is ~814 KiB,
exceeding the 256 KiB client-side annotation limit) and `prune: false` so an
accidental Git edit cannot cascade-delete installed Operators.
