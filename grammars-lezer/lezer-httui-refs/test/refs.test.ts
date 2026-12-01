import { describe, expect, it } from "vitest";
// @ts-expect-error — parser is generated at build time
import { parser } from "../src/parser.js";

/** Extract the list of top-level node names from a parse tree string.
 *
 * Lezer's `Tree.toString()` returns something like
 * "File(Text,Ref(RefBody(Identifier,DotPath(Dot,PathSegment(Identifier)))))".
 * We just want to know which constructs the parser recognized.
 */
function nodeNames(input: string): string[] {
  const tree = parser.parse(input);
  const names: string[] = [];
  tree.iterate({
    enter(node) {
      names.push(node.name);
    },
  });
  return names;
}

describe("lezer-httui-refs", () => {
  describe("ref forms", () => {
    it("parses {{alias}}", () => {
      const names = nodeNames("{{req1}}");
      expect(names).toContain("Ref");
      expect(names).toContain("RefBody");
      expect(names).toContain("Identifier");
    });

    it("parses {{alias.path}}", () => {
      const names = nodeNames("{{req1.body}}");
      expect(names).toContain("Ref");
      expect(names).toContain("DotPath");
      expect(names).toContain("PathSegment");
    });

    it("parses multi-segment path {{alias.a.b.c}}", () => {
      const names = nodeNames("{{req1.body.users.name}}");
      const pathSegments = names.filter((n) => n === "PathSegment");
      // alias is the leading Identifier, then 3 path segments
      expect(pathSegments.length).toBe(3);
    });

    it("parses array index {{alias.path[0]}}", () => {
      const names = nodeNames("{{req1.body.users[0]}}");
      expect(names).toContain("IndexAccess");
      expect(names).toContain("Number");
    });

    it("parses nested index path {{alias.a[0].b}}", () => {
      const names = nodeNames("{{req1.body.users[0].id}}");
      expect(names).toContain("IndexAccess");
      const pathSegments = names.filter((n) => n === "PathSegment");
      expect(pathSegments.length).toBeGreaterThanOrEqual(2);
    });

    it("parses {{ENV_VAR}} (uppercase identifier, no dot)", () => {
      const names = nodeNames("{{API_TOKEN}}");
      expect(names).toContain("Ref");
      // Env vars are syntactically identical to aliases at this layer;
      // disambiguation happens in the semantic walk (OCaml side).
    });

    it("parses the positional alias {{$prev.body.id}}", () => {
      const names = nodeNames("{{$prev.body.id}}");
      expect(names).toContain("Prev");
      expect(names.filter((n) => n === "PathSegment").length).toBe(2);
    });

    it("parses numeric dotted segments {{a.results.0.id}}", () => {
      const names = nodeNames("{{a.results.0.id}}");
      expect(names.filter((n) => n === "PathSegment").length).toBe(3);
      expect(names).toContain("Number");
    });
  });

  describe("refs to another note", () => {
    /** The text each NotePath node spans. */
    function notePaths(input: string): string[] {
      const out: string[] = [];
      parser.parse(input).iterate({
        enter(node) {
          if (node.name === "NotePath")
            out.push(input.slice(node.from, node.to));
        },
      });
      return out;
    }

    it("parses a note path with folders as one token", () => {
      const input = "{{notes/api/auth.md/login.response.body.token}}";
      expect(notePaths(input)).toEqual(["notes/api/auth.md/"]);
      const names = nodeNames(input);
      expect(names).not.toContain("⚠");
      expect(names.filter((n) => n === "PathSegment").length).toBe(3);
    });

    it("parses a note at the vault root", () => {
      expect(notePaths("{{auth.md/login.response.status}}")).toEqual([
        "auth.md/",
      ]);
    });

    it("parses a note path without a dot path", () => {
      const names = nodeNames("see {{auth.md/login}} here");
      expect(names).toContain("NotePath");
      expect(names).not.toContain("DotPath");
      expect(names).not.toContain("⚠");
    });

    it("splits at the last .md/", () => {
      expect(notePaths("{{old.md/a.md/req.response}}")).toEqual([
        "old.md/a.md/",
      ]);
    });

    it("keeps a field named md a plain ref", () => {
      const names = nodeNames("{{req.response.md}}");
      expect(names).not.toContain("NotePath");
      expect(names.filter((n) => n === "PathSegment").length).toBe(2);
    });

    it("never gives $prev a note path", () => {
      expect(nodeNames("{{a.md/$prev.body}}")).toContain("⚠");
    });
  });

  describe("text + refs interaction", () => {
    it("parses surrounding text", () => {
      const names = nodeNames("hello {{req1}} world");
      expect(names).toContain("Text");
      expect(names).toContain("Ref");
    });

    it("parses multiple refs in one document", () => {
      const names = nodeNames("a {{x}} b {{y.z}} c");
      const refs = names.filter((n) => n === "Ref");
      expect(refs.length).toBe(2);
    });

    it("treats single { as text (not delimiter)", () => {
      const names = nodeNames("a { b } c");
      expect(names).toContain("Text");
      // No Ref should appear — single brace doesn't open a ref.
      expect(names.filter((n) => n === "Ref").length).toBe(0);
    });

    it("handles empty document", () => {
      const names = nodeNames("");
      expect(names).toEqual(["File"]);
    });
  });

  describe("error recovery", () => {
    it("recovers from unclosed ref {{alias", () => {
      // Lezer should produce a tree even with syntax errors (recovery).
      const tree = parser.parse("text {{alias and more text");
      expect(tree).toBeDefined();
      // Error nodes are expected; we don't assert exact shape, just
      // that the parser doesn't throw.
    });

    it("recovers from empty ref {{}}", () => {
      const tree = parser.parse("{{}}");
      expect(tree).toBeDefined();
    });
  });
});
