# Easy Multi-Cloud Setup: Info

Related:  
[multi-cloud-setup.md](./multi-cloud-setup.md) (manual reference)  
[verda-instance-setup.md](./verda-instance-setup.md)  
  
The script:  
[multicloud-setup.sh](../tools/multicloud-setup.sh)

## Goal

Replace the manual multi-cloud setup with one command and ultimately have cluster-b provision and connect itself when external compute is needed, then disappear when idle.

## Usage

```
./multicloud-setup.sh <verda-public-ip> [--gpu] [--with-inference]
```

- `--gpu` & `--with-inference` are optional. More details in the header of the script.
- The script currently requires creating the Verda VM first through the Verda web UI. The next step is to automate this as well.
- **IMPORTANT:** you must add the SSH public key of the cPouta VM you're running the script from during Verda instance creation. This should be in `~/.ssh`. You can generate a keypair with `ssh-keygen` if you don't have one.
