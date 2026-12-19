## Summary of What We Worked On

We built and debugged a deterministic, Makefile-driven local CI/CD and failure-drill pipeline for a Go app (`devops-app`) running on Docker Compose (`platform` project) behind Traefik (`:80`), with Prometheus/Alertmanager, Grafana, and Jenkins (`:8081`, configured via JCasC).

Key work items covered:
* **Deploy & Rollback Pipeline:** Hardened `scripts/deploy.sh` (concurrency lock via `flock`, immutable versioned tags, `/health` gate with rollback) and wired `Makefile` targets (`deploy`, `rollback`, `bad-deploy`, `break`) so version/retry/project variables propagate cleanly.
* **Failure Drills:** Added/refined `bad-deploy` and `break` to simulate bad versions, assert rollback to `PREV`, and burst `/error` traffic to test Prometheus alerts and webhook logs.
* **Jenkins REST Triggering:** Resolved `404` / `403` crumb errors on `http://localhost:8081`, discovered the actual JCasC job is `platform-ci-cd`, and clarified the execution direction (`platform-ci-cd` invokes `make deploy`; `make deploy` itself stays local).

---

## Key Decisions

| Area | Decision | Rationale |
| :--- | :--- | :--- |
| **Deployment authority** | `make deploy` runs locally (`./scripts/deploy.sh`); Jenkins (`platform-ci-cd`) triggers it rather than `make deploy` calling Jenkins | Keeps a single deterministic deploy primitive; avoids circular or hidden remote triggers. |
| **Project & file scoping** | Explicitly pass `COMPOSE_PROJECT` / `COMPOSE_FILE` (`platform` / `docker-compose.yml`) into `scripts/deploy.sh` and `Makefile` | Prevents accidental drift into default/wrong Compose projects. |
| **Failure-drill naming** | Keep `break` and `bad-deploy` as the canonical targets | Preserves existing `Makefile` ergonomics while supporting `BAD_VERSION` / `PREV` overrides. |
| **Jenkins API auth** | Use crumb + cookie jar (`curl -g` for job queries) against `/job/platform-ci-cd` | Matches the actual JCasC job path and clears `403` CSRF blocks. |

---

## Suggestions You Changed or Rejected

* **Target renaming / aliasing (`bad-deploy` & `break`):** You already had `break` in your `Makefile` (initially noted with a typo), so you kept your existing `break` target rather than replacing it with a `bad-deploy`-only alias.
* **Testing exact shorthand names:** You asked to test `brek` and `bd-deploy`, which don't exist in your `Makefile`—leaving the canonical `break` and `bad-deploy` names in place (with optional aliases only if you want them).
* **Assuming `make deploy` triggers Jenkins:** The workflow stays `Jenkins -> make deploy` rather than wiring `make deploy` to `POST` to `:8081`.

---

## Open Issues

1. **End-to-end verification of `platform-ci-cd`:** Confirm whether `platform-ci-cd` defines parameters (`VERSION`/`PREV`) and actually updates `devops-app` on `localhost:80` (checking Docker socket/agent scope if containerized).
2. **Hardening `scripts/deploy.sh` & `Makefile` in-repo:** Ensure the patched `COMPOSE_PROJECT`/`COMPOSE_FILE` scoping, `RETRIES`/`SLEEP_SEC` forwarding, and strict rollback exit check in `break` are all saved and re-tested together.
3. **Alert-burst & rollback edge cases:** Verify `/health` matching against your exact JSON schema and confirm `alert-webhook` / Prometheus alert firing timing during `make break`.