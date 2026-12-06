-- run_all.luau — Lune test entry point for Cash Empire Tycoon pure logic tests.
-- Run via: lune run RobloxTycoon/_unit_tests/run_all.luau
-- Or via:  .\scripts\test.ps1

local process = require("@lune/process")

local suites = {
	{ name = "deepCopy",          module = require("./test_deepcopy")           },
	{ name = "makeDefaultData",   module = require("./test_make_default_data")  },
	{ name = "mergeWithDefaults", module = require("./test_merge_defaults")     },
	{ name = "receiptProcessor",  module = require("./test_receipt_processor")  },
}

local totalPassed = 0
local totalFailed = 0

for _, suite in ipairs(suites) do
	local passed, failed = suite.module.run()
	totalPassed = totalPassed + passed
	totalFailed = totalFailed + failed
	print(string.format("  %s: %d passed, %d failed", suite.name, passed, failed))
end

print(string.rep("-", 50))
print(string.format("TOTAL: %d passed, %d failed", totalPassed, totalFailed))

if totalFailed > 0 then
	process.exit(1)
end
