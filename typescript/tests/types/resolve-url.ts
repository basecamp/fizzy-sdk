// Type-level test: a resolved resource narrows on its kind to the arguments
// its generated service method takes.
import { createFizzyClient, type ResolvedUrl } from "../../src/index.js";

const client = createFizzyClient({ accessToken: "t" }).forAccount("1234567");
const resolved: ResolvedUrl = client.resolveUrl("https://app.fizzy.do/1234567/cards/42");

if (resolved.outcome === "resource") {
  switch (resolved.kind) {
    case "Card": {
      const [{ value: cardNumber }] = resolved.params;
      void client.cards.get(cardNumber);
      if (resolved.anchor) void client.comments.get(cardNumber, resolved.anchor);
      break;
    }
    case "Comment": {
      const [{ value: cardNumber }, { value: commentId }] = resolved.params;
      void client.comments.get(cardNumber, commentId);
      break;
    }
    case "Board": {
      const op: "GetBoard" = resolved.operation;
      void op;
      // @ts-expect-error a board id is a string, not a card number
      void client.cards.get(resolved.params[0].value);
      break;
    }
  }
} else if (resolved.outcome === "other_account") {
  const id: string = resolved.accountId;
  void id;
}
