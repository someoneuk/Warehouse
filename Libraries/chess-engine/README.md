# MaiaInfer.luau API

```lua
local Maia = loadstring(readfile("MaiaInfer.luau"))()
```

## `Maia.Infer(fen, historyFens?)`

```lua
local r = Maia.Infer("rnbqkbnr/pppppppp/8/8/4P3/8/PPPP1PPP/RNBQKBNR b KQkq - 0 1")
```

- `fen` — position to evaluate.
- `historyFens` — optional previous positions, most recent first.

Board form: `Maia.Infer(squares, opts?, historyBoards?)` — see
`Maia.InferBoard` below. When calling this form directly, `opts` must
contain at least one of `stmWhite`, `stm`, `sideToMove`, or `castling`,
otherwise it is treated as history.

## `Maia.InferBoard(squares, opts?, historyBoards?)`

```lua
local r = Maia.InferBoard(mySquares, { stm = "b" })
```

Same as the board form of `Maia.Infer`: converts the board, runs the
model, and returns the same result table.

## `Maia.BestMove(...)`

```lua
local move = Maia.BestMove(fen)                      -- FEN form
local move = Maia.BestMove(mySquares, { stm = "b" }) -- board form
```

Same arguments as `Maia.Infer`. Returns only `bestMove`, for when you
just need the move.

## `Maia.BoardToFen(squares, opts?)`

```lua
local fen = Maia.BoardToFen(mySquares, { stm = "b" })
-- fen == "rnbqkbnr/pppppppp/8/8/4P3/8/PPPP1PPP/RNBQKBNR b KQkq - 0 1"
```

Returns the FEN string for a board table, without running inference.

## Board input (`squares`)

Either an array of 64 cells in order `a8, b8, ..., h8, a7, ..., h1`, or a
map keyed by square name: `{ a8 = "r", e4 = "Pe4", h1 = "R" }`.

Cell values:

- `0`, `false`, `nil`, `""` — empty square.
- `"Nc3"`, `"pe5"`, `"Q"`, `"k"` — first letter is the piece (`N` =
  knight); uppercase = White, lowercase = Black; text after the letter
  is ignored.
- `"wNc3"`, `"bPe4"` — colour prefix + uppercase piece letter.
- `"white knight"`, `"black pawn"` — piece word with a colour word.
- Numbers `1..6` = `P,N,B,R,Q,K`, negative = Black, `0` = empty.
- Tables with a `Name`/`name`/`Piece`/`piece`/`Type`/`type` string field,
  and Roblox `Instance`s (by `Name`, colour overridable via `Color`/
  `Team`/`Owner`/`IsWhite` attributes) — parsed as above.

## Options (`opts`)

| Field | Values | Default |
|---|---|---|
| `stmWhite` | boolean | `true` |
| `stm` / `sideToMove` | `"w"`/`"white"`/`true` = White, otherwise Black | used only if `stmWhite` is absent |
| `castling` | e.g. `"KQkq"`, `"-"` | inferred from king/rook home squares |
| `ep` / `enPassant` | e.g. `"e3"`, `"-"`, or square number `0..63` (`a1 = 0`) | `"-"` |
| `half` / `halfmove` | number | `0` |
| `fullmove` / `full` | number | `1` |

## Return value

`Maia.Infer` / `Maia.InferBoard` return a table:

| Field | Meaning |
|---|---|
| `bestMove` | UCI move (`"e2e4"`, `"a7a8q"`) with the highest model score among legal moves; `nil` if there are none |
| `wdl` | `{ win, draw, loss }` probabilities for the side to move, from the model's value head |
| `topMoves` | up to 5 `{ move, score }` entries, best first; `score` is the raw policy logit, only comparable within the same position |
| `legalMoveCount` | number of legal moves found |
| `status` | `"ok"`, `"checkmate"`, or `"stalemate"` |
| `fen` | the FEN evaluated (generated from the board, for board input) |
