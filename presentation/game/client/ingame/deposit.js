export function findDepositBank(card, banks) {
  return banks.find((bank) => card.joker || bank.figure === card.figure) || null;
}
