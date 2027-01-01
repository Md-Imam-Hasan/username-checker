# Username Checker

A small Rails 8 (API-only) app that experiments with fast **username availability checks**. Before it asks PostgreSQL "is this name taken?", the `User` model consults an in-memory **Bloom filter** built from every existing username. If the filter has never seen the name, it cannot be in the set the filter was built from, so the database query is skipped entirely; only when the filter says "maybe" does the app fall back to a real `SELECT`. The repo also includes a **batch user generator** that bulk-inserts fake users (1,000 rows per `insert_all`) so the approach can be exercised against a realistically large table.

> Status: an experiment / proof of concept. There are no HTTP endpoints besides the Rails health check; you drive it from the Rails console. See [Limitations](#limitations).

## How it works

### Architecture at a glance

```mermaid
%%{init: {"theme": "base", "themeVariables": {"fontFamily": "ui-sans-serif, system-ui, -apple-system, Segoe UI, sans-serif", "fontSize": "15px", "lineColor": "#64748b", "primaryTextColor": "#0f172a", "edgeLabelBackground": "#f8fafc", "clusterBkg": "transparent", "clusterBorder": "#94a3b8", "titleColor": "#64748b"}, "flowchart": {"curve": "basis", "padding": 14}}}%%
flowchart LR
    subgraph app["Rails process (Puma worker, console or runner)"]
        direction TB
        M["👤 <b>User model</b><br/>unique_username_with_bloom"]:::entry
        BF["⚡ <b>User.bloom_filter</b><br/>in-memory bit array<br/>1.44M bits · 10 hashes"]:::fast
        UG["🏭 <b>UserGenerator</b><br/>own BloomFilter per run"]:::fast
    end
    PG[("🗄️ <b>PostgreSQL</b><br/>users table")]:::db
    RD[("<b>Redis</b><br/>bloom_filter_data")]:::store

    PG == "① User.pluck on first use" ==> BF
    M == "② include? / add" ==> BF
    M -. "③ exists? only on a filter hit" .-> PG
    BF -. "snapshot on every add<br/>(never read back)" .-> RD
    UG == "insert_all · 1,000 rows per batch" ==> PG

    style app fill:transparent,stroke:#6366f1,stroke-width:2px,stroke-dasharray:6 4

    classDef entry fill:#e0e7ff,stroke:#4f46e5,stroke-width:2px,color:#1e1b4b
    classDef fast fill:#d1fae5,stroke:#059669,stroke-width:2px,color:#064e3b
    classDef db fill:#e0f2fe,stroke:#0284c7,stroke-width:2px,color:#082f49
    classDef store fill:#ffe4e6,stroke:#e11d48,stroke-width:2px,color:#4c0519
```

The filter is built once per process from the `users` table, the first time a username is validated. After that, a name the filter has never seen is accepted without touching PostgreSQL. Only filter hits go to the database.

### 1. Validating a username

`User` has a custom validation, `unique_username_with_bloom` ([`app/models/user.rb`](app/models/user.rb)), that runs on every `valid?` / `save`. The filter is a single process-wide instance returned by `User.bloom_filter`, built from the `users` table the first time it is needed (guarded by a mutex so concurrent Puma threads build it only once).

```mermaid
%%{init: {"theme": "base", "themeVariables": {"fontFamily": "ui-sans-serif, system-ui, -apple-system, Segoe UI, sans-serif", "fontSize": "15px", "lineColor": "#64748b", "primaryTextColor": "#0f172a", "edgeLabelBackground": "#f8fafc", "clusterBkg": "transparent", "clusterBorder": "#94a3b8", "titleColor": "#64748b"}, "flowchart": {"curve": "basis", "padding": 14}}}%%
flowchart TD
    A(["✍️ <b>User#valid?</b> / <b>save</b>"]):::entry --> B{"username<br/>blank?"}:::decision
    B -- yes --> Z(["❌ presence validation fails"]):::bad
    B -- no --> C{"⚡ User.bloom_filter.include?<br/>(username.downcase)"}:::decision

    subgraph mem[" "]
        D["User.bloom_filter.add(name)<br/>set bits in memory<br/>+ snapshot to Redis"]:::fast
        OK(["✅ valid: name is new"]):::good
    end

    subgraph dbp[" "]
        E[("SELECT 1 FROM users<br/>WHERE username = ?<br/>LIMIT 1")]:::db
        TAKEN(["❌ invalid: is already taken"]):::bad
        FP(["✅ valid: it was a false positive"]):::good
    end

    C == "⚡ miss: never seen<br/>skip PostgreSQL" ==> D
    D --> OK
    C -. "🗄️ hit: maybe seen<br/>ask PostgreSQL" .-> E
    E -- "row found" --> TAKEN
    E -- "no row" --> FP

    style mem fill:transparent,stroke:#059669,stroke-width:2px,stroke-dasharray:6 4
    style dbp fill:transparent,stroke:#0284c7,stroke-width:2px,stroke-dasharray:6 4

    classDef entry fill:#e0e7ff,stroke:#4f46e5,stroke-width:2px,color:#1e1b4b
    classDef decision fill:#fef3c7,stroke:#d97706,stroke-width:2px,color:#451a03
    classDef fast fill:#d1fae5,stroke:#059669,stroke-width:2px,color:#064e3b
    classDef db fill:#e0f2fe,stroke:#0284c7,stroke-width:2px,color:#082f49
    classDef good fill:#dcfce7,stroke:#16a34a,stroke-width:2px,color:#14532d
    classDef bad fill:#ffe4e6,stroke:#e11d48,stroke-width:2px,color:#4c0519
```

The filter only ever answers *"definitely not present"* or *"possibly present"*, so the expensive path (a database round trip) is taken only for names that really exist plus a small, tunable fraction of false positives.

### 2. The Bloom filter

[`app/lib/bloom_filter.rb`](app/lib/bloom_filter.rb) is a hand-rolled implementation on top of the [`bitarray`](https://rubygems.org/gems/bitarray) gem:

- **Sizing** uses the standard formulas for `n` expected items and a target false-positive rate `p`: bit count `m = ⌈-n·ln(p) / (ln 2)²⌉`, hash count `k = ⌈(m/n)·ln 2⌉`.
- **Hashing** derives `k` indexes by hashing `"#{item}-#{i}"` with SHA-256 for `i = 0…k-1`, each taken modulo `m`.
- **Build:** the constructor loads every `username` from the `users` table (`User.pluck(:username)`), lowercases it and sets its bits.
- **Persistence:** after the preload and after every `add`, the whole bit array is `Marshal`-dumped into Redis under the key `bloom_filter_data`. (The snapshot is written but never read back; see [Limitations](#limitations).)

Two configurations are used in the code:

| Where | Expected items `n` | False-positive rate `p` | Bits `m` | Hashes `k` | Memory |
|---|---|---|---|---|---|
| `User.bloom_filter` (model validation) | 100,000 | 0.001 (0.1%) | 1,437,759 | 10 | ~176 KiB |
| `UserGenerator` (per run) | `2 × total_users` | 0.0001 (0.01%) | e.g. 38,340,234 for 1M users | 14 | e.g. ~4.6 MiB for 1M users |

### 3. Generating users in bulk

[`app/services/user_generator.rb`](app/services/user_generator.rb) fills the table with fake users. It builds its **own** Bloom filter (pre-loaded from the database, sized for twice the requested count) to avoid generating duplicates without querying the database for each candidate.

```mermaid
%%{init: {"theme": "base", "themeVariables": {"fontFamily": "ui-sans-serif, system-ui, -apple-system, Segoe UI, sans-serif", "fontSize": "15px", "lineColor": "#64748b", "primaryTextColor": "#0f172a", "edgeLabelBackground": "#f8fafc", "clusterBkg": "transparent", "clusterBorder": "#94a3b8", "titleColor": "#64748b"}, "flowchart": {"curve": "basis", "padding": 14}}}%%
flowchart TD
    S(["🏭 <b>UserGenerator.generate(total)</b>"]):::entry --> F["⚡ new BloomFilter<br/>n = 2 × total · p = 0.0001<br/>preloads existing usernames"]:::fast
    F --> L{"batches left?<br/>⌈total / 1000⌉ in all"}:::decision
    L -- no --> DONE(["✅ print summary"]):::good

    subgraph batch["🔁 One batch of 1,000"]
        G["🎲 generate 1,000 usernames<br/>each checked against the filter"]:::fast
        I[("🗄️ User.insert_all(batch)<br/>one multi-row INSERT")]:::db
        RT{"fewer than 3<br/>attempts so far?"}:::decision
    end

    L -- yes --> G
    G --> I
    I == ok ==> L
    I -. error .-> RT
    RT -- "yes: sleep 1s, retry" --> G
    RT -- no --> X(["❌ raise: batch failed after 3 attempts"]):::bad

    style batch fill:transparent,stroke:#d97706,stroke-width:2px,stroke-dasharray:6 4

    classDef entry fill:#e0e7ff,stroke:#4f46e5,stroke-width:2px,color:#1e1b4b
    classDef decision fill:#fef3c7,stroke:#d97706,stroke-width:2px,color:#451a03
    classDef fast fill:#d1fae5,stroke:#059669,stroke-width:2px,color:#064e3b
    classDef db fill:#e0f2fe,stroke:#0284c7,stroke-width:2px,color:#082f49
    classDef good fill:#dcfce7,stroke:#16a34a,stroke-width:2px,color:#14532d
    classDef bad fill:#ffe4e6,stroke:#e11d48,stroke-width:2px,color:#4c0519
```

Each username in a batch is produced like this:

1. Build a candidate: a Faker username, 6 random hex characters and the last 4 digits of the current time, joined with `_`, stripped to `a–z 0–9 _` and cut to 25 characters.
2. If the filter has never seen the candidate, add it to the filter and use it.
3. If the filter says "maybe seen", try a new candidate. After more than 3 such hits, fall back to `user_` plus 20 random hex characters.

`insert_all` writes each batch in a single SQL statement and skips Active Record validations and callbacks, so the generator never runs the model's Bloom-filter validation.

### Why a Bloom filter?

- **No false negatives.** If the filter says a name is absent, it is absent (from the set the filter was built from), so the "name is free" answer needs no database confirmation.
- **Tunable false positives.** A "maybe present" answer is confirmed by the database, so a false positive costs one extra query and never produces a wrong answer. The rate is a constructor argument: 0.1% for model validation, 0.01% for the generator.
- **Small memory, fewer round trips.** 100,000 names fit in ~176 KiB of bits, and checks for new names (the common case at sign-up) are answered by ten SHA-256 hashes in memory instead of a query to PostgreSQL. (In this code, adding the new name then writes a Redis snapshot; see [Limitations](#limitations).)

## Tech stack

- Ruby 3.4.13, Rails 8.1 in API-only mode
- PostgreSQL (Docker Compose uses `postgres:13-alpine`)
- Redis 6 (via the `redis` 4.x and `hiredis` gems), used for the filter snapshot
- `bitarray` for the filter's bit storage, `faker` for generated usernames
- Docker / Docker Compose (plus pgAdmin for browsing the database), Kamal config from the Rails 8 generator
- GitHub Actions CI: Brakeman, RuboCop, tests

## Project structure

```text
app/
  lib/bloom_filter.rb             # Bloom filter: sizing, SHA-256 hashing, DB preload, Redis snapshot
  models/user.rb                  # presence + Bloom-filter-backed uniqueness validation; lazy User.bloom_filter
  services/user_generator.rb      # bulk fake-user generator (batches of 1,000, insert_all, retries)
config/
  database.yml                    # PostgreSQL, reads DATABASE_URL
  deploy.yml                      # Kamal deploy config (generator template)
db/
  migrate/…_create_users.rb       # users(username, timestamps)
  schema.rb
docker-compose.yml                # web, db (Postgres), redis, pgadmin
Dockerfile                        # development image (ruby:3.4.13-slim)
pgadmin/servers.json              # pre-registers the Compose Postgres in pgAdmin
.github/workflows/ci.yml          # Brakeman, RuboCop, tests
```

## Running locally

Redis must be reachable whenever usernames are validated, because the filter writes its snapshot there.

### With Docker Compose

Compose starts Rails on port 3000, PostgreSQL on 5432, Redis on 6379 and pgAdmin on 5050 (login `admin@admin.com` / `admin`, with the database pre-registered from `pgadmin/servers.json`). The project directory is bind-mounted into the container, so code changes apply without rebuilding.

```bash
docker compose build
docker compose up -d db redis

docker compose run --rm web bin/rails db:prepare   # create the database and load the schema

docker compose up -d web
curl -i http://localhost:3000/up   # 200 OK
```

### Without Docker

You need Ruby 3.4.13, PostgreSQL and Redis running locally.

```bash
bundle install
export DATABASE_URL=postgres://postgres:password@localhost:5432/username_checker_development  # or rely on config/database.yml defaults
export REDIS_URL=redis://localhost:6379/1                                                      # defaults to localhost:6379 if unset

bin/rails db:prepare
bin/rails server
```

### Trying it out

There is no HTTP API, so use the console (`docker compose run --rm web bin/rails console`, or `bin/rails console`):

```ruby
User.create(username: "Alice")        # filter miss -> no DB query, saved
User.new(username: "Alice").valid?    # filter hit -> DB confirms -> false ("is already taken")
User.new(username: "bob").valid?      # filter miss -> true, no DB query

UserGenerator.generate(100_000)       # bulk-insert fake users, 1,000 per INSERT
```

`db/seeds.rb` is the empty Rails default. `UserGenerator` is the way to populate data. Restart the Rails process (or start a new console) after a bulk generation so `User.bloom_filter` is rebuilt with the new names.

### Tests, lint and security scan

```bash
bin/rails test      # model validation paths and the generator (needs PostgreSQL and Redis)
bin/rubocop
bin/brakeman
```

With Docker Compose: `docker compose run --rm -e RAILS_ENV=test -e DATABASE_URL=postgres://postgres:password@db:5432 web bin/rails db:test:prepare test`. GitHub Actions ([`.github/workflows/ci.yml`](.github/workflows/ci.yml)) runs Brakeman, RuboCop and the tests, with PostgreSQL and Redis services, on pushes to `main` and on pull requests.

## Deployment (Kamal)

`config/deploy.yml` and `.kamal/secrets` are the stock files from the Rails 8 generator. They still contain placeholders (`192.168.0.1`, `app.example.com`, `your-user`) and have not been adapted to this app. Before `bin/kamal setup` / `bin/kamal deploy` can work, you would at least need to:

- fill in real servers, registry and host, and supply `KAMAL_REGISTRY_PASSWORD` and `config/master.key`;
- move `bitarray` and `redis` out of the `development, test` group in the `Gemfile` (the filter needs them at runtime), and add a `production` entry to `config/database.yml`;
- give the app a reachable PostgreSQL and Redis (e.g. Kamal accessories) and set `DATABASE_URL` / `REDIS_URL`;
- use a production Dockerfile: the current one is a development image that runs `rails s` on port 3000 without the `bin/docker-entrypoint` migration step.

## Limitations

These are properties of the current code worth knowing before reusing the idea:

- **The filter lives in process memory.** Each Rails process (every Puma worker, console, runner) builds its own filter from `User.pluck(:username)` on its first validation, which is a full table scan. A name added in one process is unknown to the others until they restart, and because a filter miss skips the database, another process can accept a duplicate.
- **Redis is write-only.** The bit array is saved to Redis on every `add`, but nothing reads it back, so the snapshot isn't used to warm up new processes or share state. Each save also serializes the *entire* bit array, so every added name costs a full `SET` (in the generator, once per generated name).
- **No database-level uniqueness.** `users.username` has no unique index (and no `NOT NULL`), so the validation is check-then-insert and two concurrent requests can both pass it.
- **Case handling differs.** The filter stores lowercased names, but the confirming query is an exact, case-sensitive match. `alice` is accepted even if `Alice` exists.
- **Names are added during validation, not after save.** A record that fails to save still leaves its name in the filter. That only raises the false-positive rate; it never causes a wrong "taken".
- **Fixed capacity.** `User.bloom_filter` is sized for 100,000 names. Beyond that the false-positive rate rises, and there's no resize or rebuild other than restarting.
- **The first validation pays for the build.** The filter is built lazily, so the first username check in each process runs the full-table preload before answering.
- **Generator batches are rounded up.** It always builds whole batches of 1,000, so `generate(1_500)` creates 2,000 users. A retried batch appends new names to the batch that failed instead of starting fresh. Bulk-inserted names are not added to the running process's `User.bloom_filter`.
- **No API yet.** Only `/up` is routed; availability checks happen through the model.
