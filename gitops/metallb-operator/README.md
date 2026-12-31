# MetalLB Operator (OLM)

Installs `metallb-operator.v0.14.0` with manual InstallPlan approval. The native MetalLB
v0.16.2 data plane remains active until the separately managed MetalLB CR is synchronized.

Operator v0.14.0 watches MetalLB CRs only in its own `OPERATOR_NAMESPACE`; the operator,
OperatorGroup, compatibility hook and MetalLB CR therefore stay in `metallb-system`.
