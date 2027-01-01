# traderspost-ruby-relay

**A Ruby gem for the server of a trading app on [TradersPost](https://traderspost.io).** It stands between your app and TradersPost. To the app it looks like TradersPost, so the app uses a
[TradersPost SDK](https://docs.traderspost.io) as always, with your address as its base URL. Your server holds the tokens and the live connections, decides
which calls the app may make, and runs your own code. You do not need it for an app that talks to TradersPost by itself.

You need Ruby 3.1 or newer. The gem is not on RubyGems yet, so your `Gemfile` says where it is:

```ruby
gem 'traderspost-relay', git: 'https://github.com/TradersPost/traderspost-ruby-relay', branch: 'main'
```

[`example/server.rb`](example/server.rb) is a whole server.

**To start an app, copy the template** [traderspost-ruby-server](https://github.com/TradersPost/traderspost-ruby-server): `tp new my-app --server ruby` of the
[TradersPost command line](https://github.com/TradersPost/traderspost-cli) does that.

**The public API is not open to everyone yet.** The [documentation](https://docs.traderspost.io) has the news.

- **It can sleep.** It connects to TradersPost when a device connects, and disconnects half a minute after the last one left. Then it holds nothing open, and
  the next device wakes it. With `always_on` your own code runs for everybody who is signed in, with no device connected and again after a restart. That needs
  a host that never sleeps.
- **You decide where sign-ins are kept.** Without a `store` they are in memory and end with the process. Write the five methods of
  [`MemoryStore`](lib/traderspost/relay/memory_store.rb) for your database, and set a `secret` of 32 characters or more: what the store gets is encrypted with it.
- **More than one process can run,** behind any load balancer, with the same store and secret. One of them renews a token at a time, and your own code runs for a
  person in one of them. When that process dies, another goes on with it within two minutes.
- **`before` sees every change before it is sent,** and can change it or refuse it. `after` gets the answer. A call is never sent twice.
- **`happened` can hear a thing twice, and miss one.** After an interruption there is a new snapshot: compare it with what you knew, and look at the open orders
  before you send one.
- The devices of a person share one connection for each kind of data in a process, and with it the
  [limits of a connection](https://docs.traderspost.io/docs/developer-resources/public-api-streaming).

Everybody trades only in accounts of their own: never use the sign-in of one person for another.

## It is one program that keeps running

`listen` starts it, with the web server [Puma](https://puma.io). It uses threads, so your own code may wait: `sleep`, a database or a call holds up only the
person it is for. Each person has their own code on a thread of its own.

- **Use one process, and not Puma's workers or Unicorn,** or give several of them the same store. To put the relay into a Rack app, mount it in Puma without
  workers, and call `stop` at the end.
- **To use it next to Rails, run it as a program of its own,** and let the two talk over HTTP, a queue or the database.
- **The devices share one thread,** so there can be thousands. A person takes four threads or more while they are connected, or for as long as they are signed in
  with `always_on`. So one process is for about a thousand people at the same time. A small host that allows 256 threads holds about 35. Over that it refuses who
  is new, and the others go on. A Mac stops at about 1000 open connections to TradersPost.
- 64 requests are answered at a time. Live connections do not count.

It needs few libraries: Puma with [nio4r](https://github.com/socketry/nio4r), which Puma uses itself, and
[websocket-driver](https://github.com/faye/websocket-driver-ruby), which the TradersPost SDK uses for live data.

## Work on it

```bash
bundle install
bundle exec rake
```

The tests need no account and no network: they start a pretend TradersPost on this computer.

| File in `lib/traderspost/relay` | What is in it |
| ------------------------------- | ------------- |
| `server.rb`, `person.rb`, `stop.rb`, `refused.rb` | What you call, with `Change` in `calls.rb` |
| `memory_store.rb`, `vault.rb` | What is kept, and its encryption |
| `sign_in.rb`, `sessions.rb`, `session.rb`, `tokens.rb` | The sign-in, and the renewal of tokens |
| `calls.rb`, `api.rb` | The calls |
| `people.rb`, `member.rb`, `line.rb` | The live data, shared by the devices of a person |
| `tickets.rb`, `sockets.rb`, `device.rb` | The connections of the devices |
| `room.rb` | How much a process can hold |
| `own_code.rb` | Runs your own code, in one process at a time |

What is marked `@api private` can change at any time.

## License

[Apache 2.0](LICENSE)
