.PHONY: check lint package trials

check: lint package trials

lint:
	swiftlint lint --strict
	git ls-files -z -- '*.sh' '*.bash' | xargs -0 -r shellcheck

# One at a time, as in CI: side by side, the tests slow each other past the times they check.
package:
	swift test --no-parallel
	swift build -c release

# These executables live outside SwiftPM and each has its own @main.
typecheck = swiftc -typecheck -swift-version 6 -warnings-as-errors -whole-module-optimization -package-name skynoob
trials:
	node --test Tests/*.test.mjs
	@set -e; for file in Tests/*.mjs; do node --check "$$file"; done
	$(typecheck) -parse-as-library Tests/RefreshTrial.swift
	@set -e; for file in Tests/*.swift; do \
		case "$$file" in Tests/RefreshTrial.swift) continue ;; esac; \
		echo "Checking $$file"; \
		$(typecheck) Sources/Agent/*.swift "$$file"; \
	done
