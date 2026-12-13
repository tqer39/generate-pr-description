# 開発言語の選定

## 要件

GitHub Actions の composite action として、PR の差分から title と description を生成する。
利用先のランナーで追加の準備なしに動き、OpenAI 互換の API クライアントを使えること。

## 候補

Python と Go を、実装済みのコード、API クライアントの成熟度、配布方法から比較する。

## 選定理由

Python を採用する。既存の実装とテストが Python で、openai の公式 SDK を使える。
composite action の中で uv により依存を入れるので、利用先にランタイムの準備を求めない。
