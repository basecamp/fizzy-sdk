/**
 * Type-level tests for page siblings, compiled by `npm run typecheck` and
 * never run. README "Single-page reads": a sibling's walk-required query
 * parameters are optional in its signature (needed for the first page,
 * ignored with a continuation); path parameters stay required; the walk's own
 * signature is unchanged.
 */
import type { CardsService } from "../../src/generated/services/cards.js";

declare const cards: CardsService;

export async function pageSiblingSignatures(): Promise<void> {
  await cards.searchCardsPage({ continuation: "https://fizzy.example.test/999/search.json?q=bug&page=2" });
  await cards.searchCardsPage({ q: "bug" });
  await cards.searchCardsPage();
  // @ts-expect-error q is still a string
  await cards.searchCardsPage({ q: 1 });

  await cards.searchCards({ q: "bug" });
  // @ts-expect-error the walk still requires q
  await cards.searchCards({});

  await cards.listColumnCardsPage("b1", "c1", { continuation: "https://fizzy.example.test/999/boards/b1/columns/c1/cards.json?page=2" });
  // @ts-expect-error path parameters stay required with a continuation
  await cards.listColumnCardsPage({ continuation: "https://fizzy.example.test/999/boards/b1/columns/c1/cards.json?page=2" });
}
