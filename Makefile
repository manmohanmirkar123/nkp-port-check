.PHONY: test test-keep test-nolab dry-run lab-up lab-down remote site-up site-check site-down site-test
test:        ; ./test-all.sh
test-keep:   ; ./test-all.sh --keep
test-nolab:  ; ./test-all.sh --no-lab
dry-run:     ; for r in bastion cp worker; do ./nkp-port-check.sh --role $$r --dry-run --env-file site.env --csv results/plan-$$r.csv; done
lab-up:      ; docker compose -f lab/docker-compose.yml up -d --build
lab-down:    ; docker compose -f lab/docker-compose.yml down --remove-orphans
remote:      ; ./nkp-remote-check.sh -i inventory.txt -e site.env --local

# Docker lab using YOUR site IPs:  make site-up ENV=site.env [BLOCK="10.0.0.10:9440 cp1:2379"]
ENV ?= site.env
site-up:     ; lab/site-lab.sh up $(ENV) $(foreach b,$(BLOCK),--block $(b))
site-check:  ; lab/site-lab.sh check $(ENV)
site-down:   ; lab/site-lab.sh down
site-test:   ; lab/site-lab.sh up $(ENV) $(foreach b,$(BLOCK),--block $(b)) && lab/site-lab.sh check $(ENV); lab/site-lab.sh down
