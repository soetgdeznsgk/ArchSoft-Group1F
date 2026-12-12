import { describe, expect, it } from "vitest";
import { findDepositBank } from "../../../presentation/game/client/ingame/deposit.js";

describe("deposit bank selection", () => {
  const banks = [
    { id: 0, figure: 1 },
    { id: 2, figure: 4 },
  ];

  it("finds the bank matching a normal card, not just the first bank", () => {
    expect(findDepositBank({ figure: 4, joker: false }, banks)).toEqual(banks[1]);
  });

  it("allows a joker to use a bank", () => {
    expect(findDepositBank({ figure: -1, joker: true }, banks)).toEqual(banks[0]);
  });

  it("returns no bank when the card does not match", () => {
    expect(findDepositBank({ figure: 5, joker: false }, banks)).toBeNull();
  });
});
