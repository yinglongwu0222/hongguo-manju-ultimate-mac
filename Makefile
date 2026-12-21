.PHONY: build run app dmg clean

build:
	swift build -c release --arch arm64

run:
	swift run

app:
	chmod +x scripts/build-app.sh
	./scripts/build-app.sh

dmg:
	chmod +x scripts/build-app.sh
	CREATE_DMG=1 ./scripts/build-app.sh

clean:
	rm -rf .build dist
