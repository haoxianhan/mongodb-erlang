all: app

# Application.

deps:
	rebar3 get-deps

app: deps
	rebar3 compile

clean:
	rebar3 clean
	rm -f test/*.beam
	rm -f erl_crash.dump

docs: clean-docs
	rebar3 ex_doc

clean-docs:
	rm -f doc/*.html
	rm -f doc/*.epub
	rm -f doc/.build
	rm -f doc/.build.epub
	rm -f doc/search_data-*.js
	rm -f doc/*.css
	rm -f doc/*.png
	rm -f doc/edoc-info
	rm -rf doc/dist
	rm -rf doc/assets

# Tests.
tests: report-rebar3-version clean app eunit ct

eunit:
	rebar3 eunit

ct: app
	rebar3 ct

test-unit: app
	rebar3 eunit
	rebar3 ct --spec=test/unit.spec

test-integration: app
	rebar3 ct --spec=test/integration.spec

report-rebar3-version:
	rebar3 version

# Static analysis and linting.
dialyzer:
	rebar3 dialyzer

xref:
	rebar3 xref

lint:
	rebar3 lint

check: app xref dialyzer lint

# Local MongoDB containers.
compose-up:
	docker compose up -d --wait

compose-up-rs:
	docker compose --profile rs up -d --wait mongodb mongodb-auth mongodb-rs0-0 mongodb-rs0-1 mongodb-rs0-2
	docker compose --profile rs run --rm mongodb-rs0-init

compose-down:
	docker compose --profile rs down -v

.PHONY: all deps app clean docs clean-docs tests eunit ct test-unit test-integration dialyzer xref lint check report-rebar3-version compose-up compose-up-rs compose-down
