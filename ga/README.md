# PoE2 build optimizer (genetic algorithm on Path of Building)

> **Main tool: `true_ga.lua` (`run_ga.ps1` / `run_ga.sh`).** It is a canonical GA. Each
> build is a fixed-length real-valued chromosome covering the tree, ascendancy, attributes,
> supports and all gear, decoded into a build. Selection is by tournament, with uniform
> crossover, per-gene mutation and elitism. Fitness is a single number: invalid builds
> (uncapped resists, unmet attribute requirements, illegal tree) score below 1, and valid
> builds score `1 + DPS x Def^W`. Evaluation runs in parallel across `--workers N` PoB
> processes.
>
> ```powershell
> .\run_ga.ps1 --ascendancy "Smith of Kitava" --skill Sunder --pop 1000 --workers 30 --time 2700 --out out\kitava.xml --log out\progress.csv
> ```
>
> **DPS:** skills that PoB displays as average hit (Sunder, other slams) are scored on
> sustained DPS (hit DPS x attack rate x DPS multipliers, plus impale and DoT), not on
> PoB's "CombinedDPS", which for those skills is only the average hit.
>
> **Runtime patches (`patches/`)** add mechanics PoB doesn't model yet without editing
> the PoB repo. `bootstrap.lua` loads them. Set `GA_NO_PATCHES=1` to turn them off.
> - `aftershock.lua`: parses "N% Surpassing chance for (Mace) Slam Skills [you use yourself]
>   to cause an Aftershock", "...cause an additional Aftershock" and "Aftershocks deal N%
>   more damage". Covers Split the Earth, Earthbreaker, mace aftershock passives, the
>   Aftershock I/II supports and items. Slam attacks get a DPS multiplier of
>   `1 + chance/100 x aftershock-more`. This follows the game rules that an aftershock repeats
>   the initial hit in the same area and that Surpassing chance over 100% gives guaranteed
>   extra aftershocks. The PoB GUI doesn't have this patch, so its DPS for these builds is lower.
>
> The sections below describe the older heuristic optimizer `optimizer.lua` (`run.ps1`).


Runs Path of Building (PoE2) headless and uses a genetic algorithm to search for the
best build for a given ascendancy. Every candidate is scored with PoB's own
calculation engine. The result is written as a PoB build file plus an import code.

## What it evolves

- Passive tree allocation (connected, within the point budget, unlock constraints respected)
- Ascendancy node allocation (8 points by default)
- Str/Dex/Int choice on every attribute passive
- Main skill (from a candidate list, or picked automatically) and its support gems
  (gem-family conflicts respected)

Gear, jewels, config options and other skill groups (auras, buffs) come from the
**base build** you supply. Without a base build the character has no items, so attack
skills deal no damage and defences are low. Using a base build is strongly recommended.

## Requirements

- LuaJIT on PATH (`scoop install luajit`)
- The PoB repository at `../PathOfBuilding-PoE2`, or set `POB_DIR`

## Usage

```powershell
.\run.ps1 --list                                    # classes and ascendancies
.\run.ps1 --ascendancy Infernalist --skill Fireball
.\run.ps1 --build mychar.xml --ascendancy Deadeye --skill "Lightning Arrow,Tornado Shot" `
          --objective "DPS:1,TotalEHP:0.5" --require "Life>=3000,FireResist>=75" --gens 300
.\run.ps1 --import @code.txt --ascendancy Titan --skill auto --time 1800
```

Output goes to `best_build.xml` (change it with `--out`), plus:

- `best_build.xml.code.txt`: the import code. Paste it into PoB with Import/Export, then Import.
- `best_build.xml.summary.txt`: the skill setup, notables and stats.

During the run, the best build is saved on any 10th generation where it improved, so you can stop a long run early.

### Objective and constraints

- `--objective` is a product of metrics raised to exponents. `DPS:1,TotalEHP:0.5` means
  DPS × √EHP. `DPS` means CombinedDPS, falling back to the minion's DPS. You can also use
  `FullDPS` or any PoB output field (`Life`, `EnergyShield`, `Minion.Life`, `Evasion`...).
- `--require` sets soft constraints. A build that misses one is penalised more the further
  it falls short.
- Unmet Str/Dex/Int requirements for gems and gear are penalised by default. Turn this
  off with `--no-attr-check`.

Run `--help` for every option, including the GA settings (`--pop`, `--gens`, `--elite`,
`--crossover`, `--stall`, `--polish`, `--seed`).

## How it works

1. PoB is loaded headless (`bootstrap.lua`). This patches LuaJIT's `#@` header handling
   and adds zlib-backed `Deflate`/`Inflate` so import codes work.
2. Support pool: every support that can apply to each candidate skill is tested on its
   own, and the best ones are kept (`--support-pool`).
3. Node power prior: each notable, keystone, small passive and ascendancy node is added
   one at a time to a reference tree, using PoB's `addNodes` override. Each gets a weight
   that biases where trees grow and what gets pruned.
4. GA: tournament selection and elitism. Crossover takes the union of both parents' trees
   and prunes leaves, favouring nodes both parents share. Mutations swap leaves, jump to a
   new notable and trim elsewhere, cut a branch and regrow it, flip attributes, re-roll
   ascendancy nodes, swap supports, or switch skill. When progress stalls, new genomes
   are injected.
5. Polish: a greedy local search on the best build (every support in every slot, every
   attribute option, then random small tree moves).

Throughput is roughly 50–100 evaluations per second for a simple build.

## Caveats

- Only the main skill's support gems are optimized. Weapon-set passives, jewels, gear
  and masteries are not.
- Runs aren't exactly reproducible even with `--seed`, because Lua's table iteration
  order varies between processes.
- The GA finds good builds, not proven optimal ones. Longer runs (`--gens`, `--time`)
  and a realistic base build give much better results.
- Results are only as accurate as PoB's own calculations and your config tab settings
  (enemy type, conditions, charges...).
