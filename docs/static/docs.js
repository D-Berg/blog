(() => {
    const blocks = document.querySelectorAll(".code-block");
    for (const block of blocks) {
        const code = block.querySelector("pre code");
        if (!code || !navigator.clipboard) continue;

        const button = document.createElement("button");
        button.type = "button";
        button.className = "copy-button";
        button.textContent = "Copy";
        button.addEventListener("click", async () => {
            try {
                await navigator.clipboard.writeText(code.textContent || "");
                button.textContent = "Copied";
                window.setTimeout(() => {
                    button.textContent = "Copy";
                }, 1500);
            } catch {
                button.textContent = "Copy failed";
            }
        });
        block.appendChild(button);
    }

    const searchWrap = document.querySelector(".search-wrap");
    const searchInput = document.getElementById("docs-search");
    if (searchWrap && searchInput) {
        document.addEventListener("click", (event) => {
            if (!searchWrap.contains(event.target)) {
                const panel = document.getElementById("live-search");
                if (panel) panel.hidden = true;
            }
        });

        searchInput.addEventListener("focus", () => {
            const panel = document.getElementById("live-search");
            if (panel && panel.children.length > 0 && searchInput.value.trim() !== "") {
                panel.hidden = false;
            }
        });

        searchInput.addEventListener("keydown", (event) => {
            if (event.key === "Escape") {
                const panel = document.getElementById("live-search");
                if (panel) panel.hidden = true;
                searchInput.blur();
            }
        });
    }
})();
