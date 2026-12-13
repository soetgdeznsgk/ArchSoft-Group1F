
const game = {
    players: [
        { name: "Tú", cards: [], local: true },
        { name: "Jugador 2", cards: [1, 2, 3] },
        { name: "Jugador 3", cards: [1, 2, 3] },
        { name: "Jugador 4", cards: [1, 2, 3] }
    ],
    banks: [],
    hiddenCount: 48,
    visibleCard: null,
    selected: new Set(),
    hasDrawn: false,
    canDeposit: false,
    timer: 30,
    lastTick: 0,
    message: "Selecciona una carta para comenzar.",
    nextCardId: 1,
    finished: false
};

const figures = [
    { path: "./assets/carta1.png", crop: [480, 58, 419, 671] },
    { path: "./assets/carta2.png", crop: [479, 83, 420, 623] },
    { path: "./assets/carta3.png", crop: [484, 59, 413, 662] },
    { path: "./assets/carta4.png", crop: [478, 58, 421, 663] },
    { path: "./assets/carta5.png", crop: [485, 58, 414, 671] },
    { path: "./assets/carta6.png", crop: [478, 59, 420, 663] },
    { path: "./assets/carta7.png", crop: [484, 58, 415, 665] }
];
const jokers = [
    { path: "./assets/comodin1.png", crop: [27, 32, 402, 590] },
    { path: "./assets/comodin2.png", crop: [15, 16, 402, 592] },
    { path: "./assets/comodin3.png", crop: [11, 10, 402, 592] },
    { path: "./assets/comodin4.png", crop: [458, 59, 460, 655] }
];
const CARD_HEIGHT_RATIO = 1.6;

let cardBackImage;
let cardFaceImages = [];
let jokerFaceImages = [];
let tableImage;
let boardBackgroundImage;

function preload() {
    boardBackgroundImage = loadImage(
        "./assets/clasiconuevo.jpeg",
        undefined,
        () => console.error("No se pudo cargar la imagen clasiconuevo.jpeg.")
    );
    tableImage = loadImage(
        "./assets/mesaclasico.png",
        undefined,
        () => console.error("No se pudo cargar la imagen mesaclasico.png.")
    );
    cardBackImage = loadImage(
        "./assets/trasera.png",
        undefined,
        () => console.error("No se pudo cargar la imagen trasera.png.")
    );
    cardFaceImages = figures.map(figure => loadImage(
        figure.path,
        undefined,
        () => console.error(`No se pudo cargar la imagen ${figure.path}.`)
    ));
    jokerFaceImages = jokers.map(joker => loadImage(
        joker.path,
        undefined,
        () => console.error(`No se pudo cargar la imagen ${joker.path}.`)
    ));
}

function setup() {
    const host = document.getElementById("game-canvas");
    const canvas = createCanvas(host.clientWidth, 500);

    canvas.parent("game-canvas");
    textFont("Arial");

    bindButtons();
    game.lastTick = millis();

    window.addEventListener("resize", resizeGame);
    updateInterface();
}

function makeCard() {
    const id = game.nextCardId++;

    // Cuatro cartas de cada figura y comodines simulados.
    const joker = id % 15 === 0;

    return {
        id,
        figure: joker ? -1 : (id - 1) % figures.length,
        joker
    };
}

function draw() {
    background("#174c39");
    if (boardBackgroundImage && boardBackgroundImage.width > 0) {
        imageMode(CORNER);
        image(boardBackgroundImage, 0, 0, width, height);
    }

    drawTableDecoration();
    drawOtherPlayers();
    drawPiles();
    drawDeposits();
    drawLocalHand();
    updateTimer();
}

function getTableLayout() {
    const imageWidth = tableImage?.width || width;
    const imageHeight = tableImage?.height || height;
    const scale = Math.min(
        width * 0.98 / imageWidth,
        height * 0.94 / imageHeight
    );
    const tableWidth = imageWidth * scale;
    const tableHeight = imageHeight * scale;

    return {
        x: (width - tableWidth) / 2,
        y: (height - tableHeight) / 2,
        width: tableWidth,
        height: tableHeight
    };
}

function getLocalHandLayout() {
    const cards = game.players[0].cards;
    const table = getTableLayout();
    const gap = 7;
    const maxHandWidth = Math.min(width - 30, table.width * 0.68);
    const cardWidth = Math.min(
        76,
        Math.max(1, (maxHandWidth - Math.max(0, cards.length - 1) * gap) /
            Math.max(cards.length, 1))
    );
    const cardHeight = cardWidth * CARD_HEIGHT_RATIO;
    const total = cards.length * cardWidth +
        Math.max(0, cards.length - 1) * gap;
    const widthRatio = Math.min(total / (table.width * 0.94), 1);
    const safeHeight = table.height * 0.76;
    // Keep the full hand inside the oval as its width changes.
    const maxBottom = table.y + table.height / 2 +
        safeHeight / 2 * Math.sqrt(1 - widthRatio * widthRatio) - 18;

    return {
        cards,
        cardWidth,
        cardHeight,
        gap,
        total,
        startX: (width - total) / 2,
        y: maxBottom - cardHeight
    };
}

function getSidePlayerX(table, hand) {
    return Math.max(
        table.x + 88,
        Math.min(table.x + table.width * 0.25, hand.startX - 66)
    );
}

function drawTableDecoration() {
    if (!tableImage || tableImage.width === 0) return;

    const table = getTableLayout();
    imageMode(CENTER);
    image(
        tableImage,
        width / 2,
        height / 2,
        table.width,
        table.height
    );
}

function drawOtherPlayers() {
    const table = getTableLayout();
    const hand = getLocalHandLayout();
    const sideY = table.y + table.height *
        (hand.total > table.width * 0.45 ? 0.23 : 0.38);
    const positions = [
        { x: table.x + table.width * 0.27, y: table.y + table.height * 0.11 },
        { x: table.x + table.width * 0.73, y: table.y + table.height * 0.11 },
        { x: getSidePlayerX(table, hand), y: sideY }
    ];

    for (let i = 1; i < game.players.length; i++) {
        const p = game.players[i];
        const pos = positions[i - 1];
        const boxWidth = 108;

        fill("#102d25");
        stroke("#54836c");
        strokeWeight(1);
        rect(pos.x - boxWidth / 2, pos.y - 20, boxWidth, 48, 10);

        noStroke();
        fill("#ffffff");
        textAlign(CENTER, CENTER);
        textSize(13);
        text(p.name, pos.x, pos.y - 5);

        fill("#c8d9ce");
        textSize(11);
        text(`${p.cards.length} cartas`, pos.x, pos.y + 12);

        for (let j = 0; j < Math.min(p.cards.length, 4); j++) {
            drawCard(
                pos.x - 27 + j * 18,
                pos.y + 34,
                31,
                31 * CARD_HEIGHT_RATIO,
                null
            );
        }
    }
}

function drawPiles() {
    const centerX = width / 2;
    const table = getTableLayout();
    const hand = getLocalHandLayout();
    const y = table.y + table.height *
        (hand.total > table.width * 0.45 ? 0.06 : 0.10);
    const cardWidth = Math.min(70, table.width * 0.10);
    const cardHeight = cardWidth * CARD_HEIGHT_RATIO;
    const cardGap = 35;
    const hiddenX = centerX - cardWidth - cardGap / 2;
    const visibleX = centerX + cardGap / 2;

    drawCard(hiddenX, y, cardWidth, cardHeight, null);

    noStroke();
    fill("#ffffff");
    textAlign(CENTER, CENTER);
    textSize(12);
    text("Mazo oculto", hiddenX + cardWidth / 2, y + cardHeight + 14);
    text(`${game.hiddenCount} cartas`, hiddenX + cardWidth / 2, y + cardHeight + 28);

    drawCard(visibleX, y, cardWidth, cardHeight, game.visibleCard);

    fill("#ffffff");
    text("Carta vista", visibleX + cardWidth / 2, y + cardHeight + 14);
}

function drawDeposits() {
    const table = getTableLayout();
    const hand = getLocalHandLayout();
    const x = width - getSidePlayerX(table, hand);
    const y = table.y + table.height *
        (hand.total > table.width * 0.45 ? 0.24 : 0.38);
    const banks = game.banks;

    noFill();
    stroke("#c7b477");
    strokeWeight(1.5);
    rect(x - 43, y - 7, 86, 75, 8);

    if (banks.length === 0) {
        noStroke();
        fill("#c8d9ce");
        textAlign(CENTER, CENTER);
        textSize(10);
        text("Sin jugadas", x, y + 30);
    } else {
        const cardWidth = Math.min(32, 70 / banks.length);
        const cardHeight = cardWidth * CARD_HEIGHT_RATIO;
        const gap = 4;
        const totalWidth = banks.length * cardWidth + (banks.length - 1) * gap;
        banks.forEach((bank, index) => {
            const card = bank.cards[0];
            if (card) {
                drawCard(
                    x - totalWidth / 2 + index * (cardWidth + gap),
                    y + 2,
                    cardWidth,
                    cardHeight,
                    card
                );
            }
        });
    }

    noStroke();
    fill("#f3dfab");
    textAlign(CENTER, CENTER);
    textSize(12);
    text("Depósitos", x, y + 82);
    if (banks.length > 0) {
        textSize(10);
        text(`${banks.length} jugada${banks.length === 1 ? "" : "s"}`, x, y + 98);
    }
}

function drawLocalHand() {
    const { cards, cardWidth, cardHeight, gap, startX, y } = getLocalHandLayout();

    for (let i = 0; i < cards.length; i++) {
        const card = cards[i];
        const selected = game.selected.has(card.id);

        drawCard(
            startX + i * (cardWidth + gap),
            y - (selected ? 13 : 0),
            cardWidth,
            cardHeight,
            card
        );
    }

}

function drawCard(x, y, w, h, card) {
    rectMode(CORNER);
    if (!card) {
        drawCardFrame(x, y, w, h);
        drawCardBack(x, y, w, h);
        return;
    }

    if (card.joker) {
        const jokerIndex = card.id % jokerFaceImages.length;
        const face = jokerFaceImages[jokerIndex];
        const crop = jokers[jokerIndex].crop;
        if (!face || face.width === 0) {
            console.error(`No se pudo cargar la imagen ${jokers[jokerIndex].path}.`);
            return;
        }

        drawCardFrame(x, y, w, h);
        const scale = Math.min((w - 8) / crop[2], (h - 8) / crop[3]);
        const drawWidth = crop[2] * scale;
        const drawHeight = crop[3] * scale;
        imageMode(CORNER);
        image(
            face,
            x + (w - drawWidth) / 2,
            y + (h - drawHeight) / 2,
            drawWidth,
            drawHeight,
            ...crop
        );
        return;
    }

    const figure = figures[card.figure];
    const face = cardFaceImages[card.figure];
    if (!figure || !face || face.width === 0) {
        console.error(`No hay una imagen cargada para la figura ${card.figure}.`);
        return;
    }

    imageMode(CORNER);
    image(face, x, y, w, h, ...figure.crop);
}

function drawCardFrame(x, y, w, h) {
    stroke("#e2d5b2");
    strokeWeight(1.5);
    fill("#fffaf0");
    rect(x, y, w, h, 7);
}

function drawCardBack(x, y, w, h) {
    noStroke();
    if (cardBackImage) {
        imageMode(CORNER);
        image(cardBackImage, x + 5, y + 5, w - 10, h - 10);
        return;
    }

    fill("#244b3a");
    rect(x + 5, y + 5, w - 10, h - 10, 4);
}

function mousePressed() {
    const { cards, cardWidth, cardHeight, gap, startX, y } = getLocalHandLayout();

    for (let i = 0; i < cards.length; i++) {
        const x = startX + i * (cardWidth + gap);
        const selectedY = y - (game.selected.has(cards[i].id) ? 13 : 0);

        if (mouseX >= x && mouseX <= x + cardWidth &&
            mouseY >= selectedY && mouseY <= selectedY + cardHeight) {
            const id = cards[i].id;

            if (game.selected.has(id)) {
                game.selected.delete(id);
            } else {
                game.selected.add(id);
            }

            game.message = "Selección actualizada.";
            updateInterface();
            return false;
        }
    }

    return false;
}

function bindButtons() {
    document.getElementById("draw-hidden").onclick = () => {
        if (game.hasDrawn) {
            say("Ya tomaste una carta. Debes botar una para terminar.");
            return;
        }

        if (game.hiddenCount <= 0) {
            say("El mazo oculto se agotó. La ronda debe terminar sin ganador.");
            return;
        }

        game.hiddenCount--;
        game.players[0].cards.push(makeCard());
        game.selected.clear();
        game.hasDrawn = true;
        say("Tomaste una carta del mazo oculto.");
        updateInterface();
    };

    document.getElementById("draw-visible").onclick = () => {
        if (game.hasDrawn) {
            say("Ya tomaste una carta en este turno.");
            return;
        }

        if (!game.visibleCard) {
            say("No hay ninguna carta visible para tomar.");
            return;
        }

        game.players[0].cards.push(game.visibleCard);
        game.visibleCard = null;
        game.selected.clear();
        game.hasDrawn = true;
        say("Tomaste la última carta vista.");
        updateInterface();
    };

    document.getElementById("discard").onclick = () => {
        if (!game.hasDrawn) {
            say("Primero debes tomar una carta.");
            return;
        }

        if (game.selected.size !== 1) {
            say("Selecciona exactamente una carta para botar.");
            return;
        }

        const id = [...game.selected][0];
        const cards = game.players[0].cards;
        const index = cards.findIndex(c => c.id === id);

        if (index < 0) {
            say("No se encontró la carta seleccionada.");
            return;
        }

        game.visibleCard = cards.splice(index, 1)[0];
        game.selected.clear();
        game.hasDrawn = false;

        say("Carta botada. La mesa está lista para el siguiente turno simulado.");
        game.timer = 30;
        game.lastTick = millis();
        updateInterface();
    };

    document.getElementById("meld").onclick = () => {
        say("La validación completa de tríos y cuartetos se implementará en la siguiente fase.");
    };

    document.getElementById("deposit").onclick = () => {
        say("Los depósitos se habilitarán cuando esté implementada la validación de jugadas.");
    };
}

function updateTimer() {
    if (game.finished) return;

    const now = millis();
    const elapsed = (now - game.lastTick) / 1000;

    if (elapsed >= 1) {
        game.timer = Math.max(0, game.timer - Math.floor(elapsed));
        game.lastTick = now;
        updateInterface();
    }

    if (game.timer === 0) {
        game.message = "Tiempo agotado. El intercambio automático aún no está implementado.";
        updateInterface();
    }
}

function updateInterface() {
    document.getElementById("timer").textContent =
        `00:${String(game.timer).padStart(2, "0")}`;

    document.getElementById("draw-hidden").disabled =
        game.finished || game.hasDrawn || game.hiddenCount === 0;

    document.getElementById("draw-visible").disabled =
        game.finished || game.hasDrawn || !game.visibleCard;

    document.getElementById("discard").disabled = game.finished || !game.hasDrawn;
    document.getElementById("meld").disabled = game.finished;
    document.getElementById("deposit").disabled = game.finished || !game.canDeposit;

    document.getElementById("game-message").textContent = game.message;

    redraw();
}

function say(message) {
    game.message = message;
    updateInterface();
}

function resizeGame() {
    const host = document.getElementById("game-canvas");
    resizeCanvas(host.clientWidth, 500);
}
