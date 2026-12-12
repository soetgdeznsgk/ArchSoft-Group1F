package server

import (
	"testing"
	"time"

	"github.com/soetgdeznsgk/ArchSoft-Group1F/game-logic/internal/game"
)

func TestJokerWinnerGetsEnoughTimeForAudio(t *testing.T) {
	result := game.RoundResult{Round: 1, Winner: "ana", UsedJoker: true}
	out := classicOutcome([]game.Event{{Type: game.EvRoundEnded, Result: &result}})
	if !out.jokerWinner {
		t.Fatal("el resultado no indicó que la ganadora usó un comodín")
	}

	if got := roundPauseFor(out, 3*time.Second); got != 5*time.Second {
		t.Fatalf("pausa para victoria con comodín = %s, se esperaban 5s", got)
	}
	if got := roundPauseFor(outcome{}, 3*time.Second); got != 3*time.Second {
		t.Fatalf("pausa sin comodín = %s, se esperaban 3s", got)
	}
	if got := roundPauseFor(out, 7*time.Second); got != 7*time.Second {
		t.Fatalf("se redujo una pausa configurada más larga: %s", got)
	}
}
