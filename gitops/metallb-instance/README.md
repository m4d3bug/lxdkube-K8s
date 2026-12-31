# MetalLB instance

The OLM Operator reconciles this empty MetalLB CR into controller/speaker v0.14.3.
Existing IPAddressPool and L2Advertisement objects remain managed by `metallb-config`.

MetalLB v0.14.3 does not expose the newer IPAddressPool assignment status fields used by
v0.16.2. Acceptance therefore checks the actual LoadBalancer Service addresses and data path.
