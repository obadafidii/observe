#!/usr/bin/env bash
# Checks the API docs, runs every test, then checks that each file in compile_fail/ is rejected
# with the error on its "# expect:" line.
set -uo pipefail
cd "$(dirname "$0")/.."
status=0

mojo doc --diagnose-missing-doc-strings -Werror -o /dev/null observe || status=1

# The pages in docs/ have to match the docs in the code.
python3 docs/generate.py --check || status=1

# The files that the example generated have to be current.
mojo run -I . examples/http_server.mojo check || status=1

# So do those in max/, whose metrics have to exist in MAX.
mojo run -I . max/generate.mojo check || status=1
python3 tests/max.py names || status=1

python3 tests/tls/run.py || status=1
python3 tests/examples.py || status=1

for test in tests/test_*.mojo; do
    mojo run -D ASSERT=all -I . "$test" || status=1
done

for file in tests/compile_fail/*.mojo; do
    expected=$(sed -n 's/^ *# expect: //p' "$file")
    output=$(mojo build -I . "$file" -o /dev/null 2>&1)
    if [[ $? -ne 0 && "$output" == *"$expected"* ]]; then
        echo "rejected as expected: $file"
    else
        echo "FAILED: $file did not fail with: $expected"
        status=1
    fi
done
exit $status
