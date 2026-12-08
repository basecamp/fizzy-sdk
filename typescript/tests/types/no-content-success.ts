/**
 * Type-level tests for x-fizzy-no-content-success, compiled by
 * `npm run typecheck` and never run: UpdateBoard may answer 204 with no body,
 * so BoardsService.update resolves to a board or undefined, and a caller must
 * handle the undefined before reading the board.
 */
import type { Board, BoardsService } from "../../src/generated/services/boards.js";

declare const boards: BoardsService;

type Equal<A, B> = (<T>() => T extends A ? 1 : 2) extends (<T>() => T extends B ? 1 : 2) ? true : false;
const updateResolves: Equal<Awaited<ReturnType<BoardsService["update"]>>, Board | undefined> = true;
// Every other operation keeps its non-optional result.
const getResolves: Equal<Awaited<ReturnType<BoardsService["get"]>>, Board> = true;

export async function noContentSuccessSignatures(): Promise<void> {
  void updateResolves;
  void getResolves;
  const updated = await boards.update("42", { allAccess: false, userIds: ["7"] });
  // @ts-expect-error the board may be absent (the 204)
  void updated.name;
  if (updated !== undefined) void updated.name;
}
