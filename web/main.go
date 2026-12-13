package main

import (
	"bytes"
	"encoding/json"
	"html"
	"io"
	"log"
	"net/http"
	"os"

	"github.com/gomarkdown/markdown"
	"github.com/starfederation/datastar-go/datastar"
)

type chatMessage struct {
	Role    string `json:"role"`
	Content string `json:"content"`
}

type chatRequest struct {
	Model    string        `json:"model"`
	Messages []chatMessage `json:"messages"`
}

type chatResponse struct {
	Choices []struct {
		Message chatMessage `json:"message"`
	} `json:"choices"`
	Error *struct {
		Message string `json:"message"`
	} `json:"error"`
}

func main() {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /{$}", func(w http.ResponseWriter, r *http.Request) {
		http.ServeFile(w, r, "index.html")
	})
	mux.HandleFunc("POST /chat", chat)

	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}
	addr := ":" + port

	log.Printf("Serving http://localhost%s\n", addr)
	log.Fatal(http.ListenAndServe(addr, mux))
}

func chat(w http.ResponseWriter, r *http.Request) {
	signals := struct {
		Chat string `json:"chat"`
	}{}
	if err := datastar.ReadSignals(r, &signals); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}

	payload, err := json.Marshal(chatRequest{
		Model: "openai/gpt-4o",
		Messages: []chatMessage{
			{Role: "user", Content: signals.Chat},
		},
	})
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}

	req, err := http.NewRequestWithContext(
		r.Context(),
		http.MethodPost,
		"https://openrouter.ai/api/v1/chat/completions",
		bytes.NewReader(payload),
	)
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer "+os.Getenv("OPENROUTER_API_KEY"))

	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		patchTargetText(w, r, "Request failed: "+err.Error())
		return
	}
	defer resp.Body.Close()

	body, err := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
	if err != nil {
		patchTargetText(w, r, "Could not read response: "+err.Error())
		return
	}

	var result chatResponse
	if err := json.Unmarshal(body, &result); err != nil {
		patchTargetText(w, r, "Could not decode response: "+err.Error())
		return
	}
	if resp.StatusCode != http.StatusOK {
		message := resp.Status
		if result.Error != nil && result.Error.Message != "" {
			message += ": " + result.Error.Message
		}
		patchTargetText(w, r, message)
		return
	}
	if len(result.Choices) == 0 {
		patchTargetText(w, r, "OpenRouter returned no choices.")
		return
	}

	htmlResponse := markdown.ToHTML([]byte(result.Choices[0].Message.Content), nil, nil)
	patchTargetHTML(w, r, string(htmlResponse))
}

func patchTargetText(w http.ResponseWriter, r *http.Request, text string) {
	patchTargetHTML(w, r, "<p>"+html.EscapeString(text)+"</p>")
}

func patchTargetHTML(w http.ResponseWriter, r *http.Request, fragment string) {
	sse := datastar.NewSSE(w, r)
	if err := sse.PatchElements(
		fragment,
		datastar.WithSelectorID("target"),
		datastar.WithModeInner(),
	); err != nil {
		log.Println(err)
	}
}
