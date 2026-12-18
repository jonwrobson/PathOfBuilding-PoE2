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
> **Mechanics modelled natively.** On this branch, PoB itself models Aftershocks (Surpassing
> chance, additional Aftershocks, Reverberate, Tremors, Tectonic Slams, Seismic Cry), Sunder's
> Shockwave and additional Fissures (Config options), Glory, Crushing Blow / heavy stun / maim /
> Armour Break, armour against crits / projectiles / distant hits, and about 70 more mod lines that
> PoB did not parse. That code is in ModParser, SkillStatMap, the Calc modules and ConfigOptions,
> with specs in `spec/System`. So the GA and the PoB GUI give the same numbers.
> `patches/` is still loaded by `bootstrap.lua` for any future runtime patch (`GA_NO_PATCHES=1`
> turns them off). It is empty on purpose: the old patches would double-count with the native code.
>
> The sections below describe the older heuristic optimizer `optimizer.lua` (`run.ps1`).

## GA tab in the PoB GUI

The PoB desktop app has a **GA** button in the sidebar (next to *Compare*) that opens the
*Genetic Algorithm Arena*. From there you can start `true_ga.lua`, watch it, and load the best
build into PoB.

1. Open any build. The form starts with that build's ascendancy and main skill.
2. Set **Skill**, **Pop**, **Workers** (one CPU thread each) and **Minutes** (blank or 0 means 400
   generations), then press **Start GA**. The GA runs as hidden `luajit` processes, so PoB stays
   responsive and keeps working while the GA runs.
3. Watch it run:
   - The progress bar shows generation, evaluations, time and the percentage of valid builds.
   - In the arena, each distinct build is a fighter. Size shows score (log scale), and colour shows
     valid or invalid (grey, red outline). The champion sits on the dais wearing a crown.
     Challengers fight the fighter ranked just above them, new elites get a "NEW!" tag, and a new
     champion gets a banner, confetti and a screen shake.
   - Each build gets a made-up gladiator name. The weapon, keystone and stats are in the tooltips
     and the side panel.
   - The side panel shows the reigning champion (DPS, defence, life, resistances, how long it has
     reigned), a chart of the best score, a leaderboard of the top 30 builds with clone counts
     ("x37" means 37 identical copies in the population), and a hall of fame of past champions.
4. **Load champion in PoB** loads the current best build as a new, unsaved build, so the normal
   Tree, Items, Skills and Calcs tabs show it. Your build file on disk is never written. If the
   current build has unsaved changes, PoB asks before replacing it.
   - **Auto-load new champions** does this each time the champion changes, at most every 15 s.
     If you have unsaved changes it pauses and says so; it never discards them.
5. **Stop** creates a stop file. The GA finishes the current generation, saves the champion and
   exits, and so do its workers. If it hasn't stopped after 20 s, the button becomes
   **Force kill**. Closing PoB stops the GA the same way (`--watch-pid`). If you press F5, the
   tab re-joins a run that is still going.

Each run writes to `out/gui/<date_time>/`: `champion.xml` (with `.code.txt` and
`.summary.txt` at the end), `progress.csv`, `status.lua` and `ga.log`. **Open run folder**
opens that folder. The tab and PoB's sidebar use the same calculations, so a loaded champion
shows the same DPS in PoB (sustained DPS for average-hit skills such as Sunder is in the
summary; PoB's sidebar shows their average hit).

The tab code is in `pob_ui/GATab.lua`. PoB loads it from `<PoB>/ga` or `../ga` through a small
hook in `src/Modules/Build.lua`. If neither folder exists, PoB runs exactly as before. The tab
doesn't load in headless PoB, including the GA's own workers. Set `GA_LUAJIT` to use a
specific `luajit.exe` (default: `luajit` on PATH).

GA options used by the tab (you can also use them from the command line):

- `--status FILE` writes a small Lua status table every generation, atomically. It also saves
  the champion to `--out` whenever it improves, at most every 10 s.
- `--stop-file FILE` stops cleanly when FILE appears. With `--status`, the default is `FILE.stop`.
- `--watch-pid PID` stops cleanly when process PID exits.

Without these flags, `true_ga.lua` behaves exactly as before.

## Older heuristic optimizer (`optimizer.lua`)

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
