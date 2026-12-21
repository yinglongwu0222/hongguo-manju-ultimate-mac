.PHONY: build run app install dmg clean

build:
	swift build -c release --arch arm64

run:
	swift run

app:
	chmod +x scripts/build-app.sh
	./scripts/build-app.sh

install: app
	rm -rf "/Applications/红果漫剧.app"
	cp -R "dist/红果漫剧.app" "/Applications/红果漫剧.app"
	@echo "✅ Installed to /Applications/红果漫剧.app"

dmg:
	chmod +x scripts/build-app.sh
	CREATE_DMG=1 ./scripts/build-app.sh

clean:
	rm -rf .build dist
