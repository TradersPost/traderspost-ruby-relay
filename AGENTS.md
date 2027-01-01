# Rules for working on this gem

For AI coding agents and for people. To build an app, use the template [traderspost-ruby-server](https://github.com/TradersPost/traderspost-ruby-server) instead. It does
the same as [traderspost-go-relay](https://github.com/TradersPost/traderspost-go-relay): a change of what it does belongs in both.

`bundle exec rake` has to pass before a change is done. The README says what is in which file.

1. **A token or ticket of TradersPost never leaves the server.** Not in an answer, a log or an error, and into the store only encrypted.
2. **A call is sent once.** `test/calls_test.rb` has a test that the HTTP client does not repeat one by itself. Keep it.
3. **One renewal of a token at a time,** in all processes together. A refresh token works once.
4. **An outage signs nobody out.** Neither TradersPost nor the store may be down and cost somebody their sign-in.
5. **Your own code runs for a person in one process at a time.** The claim is given back only when the code has stopped.
6. **Locks have one order:** the sign-in, all people, the person, the line, the device. Never wait for the network, the store or a thread while you hold one.
   Only the lock of a sign-in may wait for the store.
7. **Nothing waits on the thread of the devices** (`sockets.rb`), and one slow device holds up nobody: what is written to a device goes into its own queue.
8. **The app is told when data is old.** When the connection to TradersPost is lost, the devices are disconnected.
9. A change of what it does comes with a test, and the tests use no account and no network.
