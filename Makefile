.PHONY: tests test-e2e

# Tous les types de tests (aujourd'hui : e2e).
tests: test-e2e

# Bout en bout sur un cluster kind neuf (supprimé à la fin).
# make test-e2e KEEP=1 : garder le cluster pour explorer à la main.
test-e2e:
	tests/e2e/test.sh
