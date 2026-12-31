# MetalLB Operator (OLM)

Installs `metallb-operator.v0.14.0` with manual InstallPlan approval. The native MetalLB
v0.16.2 data plane remains active until the separately managed MetalLB CR is synchronized.

Operator v0.14.0 watches MetalLB CRs only in its own `OPERATOR_NAMESPACE`; the operator,
OperatorGroup, compatibility hook and MetalLB CR therefore stay in `metallb-system`.

The v0.14.0 bundle references `quay.io/metallb/controller:main` for its webhook Deployment.
The PostSync image-pin hook changes only that webhook to the bundle's intended v0.14.3 image;
the MetalLB CR controller and speaker already use v0.14.3 directly. Operator v0.14.0 also
watches CRs only in its own namespace, so all related objects remain in `metallb-system`.
