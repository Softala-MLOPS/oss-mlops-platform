# Multi-Cloud Support

Repository for OSS MLOps Multi-Cloud Support sub group.

The goal of the group is to find a solution for sharing Kubernetes resources between clusters. The main goal is to offload additional resources to clusters which have available resources.

The testing environment is a cPouta VM in CSC and a VM in Verda. The Consumer cluster runs k8s with kind (OSS-MLOps-Platform) on cPouta, and the Provider cluster runs k3s on Verda, orchestrated using the open source software Liqo.
