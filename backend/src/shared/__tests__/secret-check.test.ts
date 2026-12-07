import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { enforceSecrets, findWeakSecrets } from "../secret-check.js";

const strong = "x".repeat(40);

describe("secret check", () => {
  it("accepts a long non-default secret", () => {
    assert.deepEqual(findWeakSecrets({ JWT_ACCESS_SECRET: strong }), []);
  });
  it("flags a missing access secret", () => {
    assert.equal(findWeakSecrets({}).length, 1);
  });
  it("flags known defaults and short secrets", () => {
    assert.equal(findWeakSecrets({ JWT_ACCESS_SECRET: "change-me-in-production" }).length, 1);
    assert.equal(findWeakSecrets({ JWT_ACCESS_SECRET: "short" }).length, 1);
    assert.equal(findWeakSecrets({ JWT_ACCESS_SECRET: strong, JWT_REFRESH_SECRET: "changeme" }).length, 1);
  });
  it("warns by default and throws when REQUIRE_STRONG_SECRETS=true", () => {
    const warned: string[] = [];
    const log = { warn: (m: string) => void warned.push(m) };
    enforceSecrets(log, { JWT_ACCESS_SECRET: "short" });
    assert.equal(warned.length, 1);
    assert.throws(() => enforceSecrets(log, { JWT_ACCESS_SECRET: "short", REQUIRE_STRONG_SECRETS: "true" }), /Refusing/);
  });
});
