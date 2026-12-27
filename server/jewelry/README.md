# Jewelry-Production-Management の app.jar の作り方

受講者のアプリ Jewelry-Production-Management は、Tomcat に置いて使う war（JSP とサーブレット）です。
ほかのアプリと同じく講師画面で管理するため、小さな起動プログラムと Tomcat の部品を一緒に入れた `app.jar` にして動かしています（2026年12月27日から）。
受講者の war は変えていません。`app.jar` の中に `app.war` として、そのまま入っています。

ここにあるのは `app.jar` を作り直すためのファイルです。デプロイしても、動いているアプリは変わりません。

| ファイル | 役割 |
|---|---|
| `Main.java` | 起動プログラム。`app.war` を開いて Tomcat で動かし、DB の場所をアプリのフォルダーにつなぎ替える |
| `make_jar.py` | 起動プログラム・war・部品を1つの jar にまとめる |
| `build.sh` | 上の2つを順に動かす |

受講者の war と DB はリポジトリに入れません。

## 1. 部品を入れる（Ubuntu 24.04。WSL でもよい）

```bash
sudo apt-get install openjdk-25-jdk-headless libtomcat10-embed-java libh2-java libeclipse-jdt-core-java libtomcat10-java
```

2026年12月27日に使った版は、Tomcat 10.1.63、H2 2.2.220、JDT 3.32.0 です。
H2 は、版が変わると前の DB を開けないことがあるので、変わっていたら DB の写しで試してから使います。

## 2. 元の war を取り出す

いま動いている `app.jar` の写しから取り出せます。

```bash
python3 -c "import zipfile; open('jewelry.war','xb').write(zipfile.ZipFile('app.jar').read('app.war'))"
```

元の war の SHA256 の先頭は `b3de13cb23386bf9` です。

## 3. 作る

```bash
bash build.sh jewelry.war app-new.jar
```

同じ部品で作っても、中のファイルの日付が変わるので、`app.jar` 全体の SHA256 は毎回変わります。
2026年12月27日に、この手順で作った jar と本番の `app.jar`（SHA256 の先頭 `07b8f518d6f2b40d`）を比べ、中の 5,466 個のファイルがすべて同じになることを確かめました。

## 4. 起動のしかたと注意

```bash
java -jar app.jar --server.port=番号 --server.servlet.context-path=/b/期/番号/アプリ名
```

- 起動したフォルダーの `data/jewelry_db.mv.db` を使います。ないときは、空の DB を作らずに止まります。
- `127.0.0.1` だけで待ち受けます。外からは nginx を通します。
- 置き換えた後は、画面が開くことだけでなく、製品と宝石の件数が出ることまで確かめます。H2 の部品がないと、画面は開くのに 0 件になります。
- 受講者が Tomcat 用の war を `app.jar` として上げ直すと、起動しなくなります。
