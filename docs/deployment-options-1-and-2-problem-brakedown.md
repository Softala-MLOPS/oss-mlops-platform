# Opitions 1 and 2 problem brakedown

Brake down of the problems that are in option 1 and 2.

## Currently working
For options 1-6 all pods starts and stays running after all pods are finished using setupv2 or setupv3 scripts (setupv2.sh is set as new setup.sh) in main.
setupv2 and setupv3 only differences is having different message in end of run/try of starting creating pods setupv2 uses orginal.
And both setupv2 and setupv3 creates new crds when running, fixes the problem of to big crds for two of option 1 and 2. 

## Current problems
For options 1 and 2 the kubeflow central dashboard is not showing Notebooks, TensorBoard, etc.
Images from the kubeflow central dashboard with the errors are documented in this folder.
Katib Exprinces is giving [401] user headers not present.

## Previous version upgrades
2026-h2 update feasibility report: [https://github.com/Softala-MLOPS/WT26H2-PLATFORM-UPGRADE-AND-SECURITY-ENHANCEMENTS/blob/wt26h2-platform-initial-upgrade-raport/Upgrade-Feasibility-Reports-updated-202609.md]
From the feasibility report recomend checking if all versions are still up to date. Kubeflow bundle atleast has newer version relesed 6th of November 2026.
