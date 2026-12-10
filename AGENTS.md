# Agent instructions

- To interact with the deployed PWN v1.3 contracts (create, sign or accept loan proposals; repay, claim, extend, refinance or revoke loans; decode reverts), use the `pwn-protocol-v1-3` skill from [PWNDAO/agent-skills](https://github.com/PWNDAO/agent-skills). Install it with `npx skills add PWNDAO/agent-skills`, or read [its SKILL.md](https://github.com/PWNDAO/agent-skills/blob/main/skills/pwn-protocol-v1-3/SKILL.md) directly.
- The skill's references summarise how v1.3 works. To explain this repo's contracts, read the Solidity source: it is authoritative, and branches other than `master` may not be v1.3.
- When you change protocol behaviour, deployments or errors in this repo, check whether that skill needs the same change.
