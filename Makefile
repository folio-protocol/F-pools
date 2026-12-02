.PHONY: demo demo-price demo-stop

# One command local demo: Anvil + NVDAx5 market + UI on http://localhost:5173
demo:
	./scripts/demo.sh

# Move the mock NVDA price, e.g.  make demo-price P=250
demo-price:
	./scripts/demo-price.sh $(P)

demo-stop:
	./scripts/demo-stop.sh
