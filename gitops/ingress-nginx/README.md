# ingress-nginx

Uses the pinned controller-v1.15.1 cloud Kustomize base and patches the controller Service to
request `192.168.99.21` from MetalLB. Application Ingress resources use class `nginx`.
