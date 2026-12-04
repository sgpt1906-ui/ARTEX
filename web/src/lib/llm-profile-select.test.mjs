import assert from "node:assert/strict";
import test from "node:test";
import { NOT_SENT, fromProfileStore, toProfileStore } from "./llm-profile-select.ts";

test("an omitted setting stays omitted after opening and saving the form", () => {
  for (const value of [undefined, ""]) {
    assert.equal(fromProfileStore(value), NOT_SENT);
    assert.equal(toProfileStore(fromProfileStore(value)), "");
  }
});

test("explicit reasoning none is preserved rather than silently omitted", () => {
  assert.notEqual(NOT_SENT, "none");
  assert.equal(fromProfileStore("none"), "none");
  assert.equal(toProfileStore(fromProfileStore("none")), "none");
});

test("other thinking, effort and max-token-field values round trip unchanged", () => {
  for (const value of ["low", "medium", "high", "max", "disabled", "enabled", "max_completion_tokens"]) {
    assert.equal(toProfileStore(fromProfileStore(value)), value);
  }
});
