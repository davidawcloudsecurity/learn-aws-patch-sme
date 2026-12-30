# learn-aws-patch-sme
how to be a patch sme in 3 months
- Explain SSM Agent and its tasks performed on the managed instance
- Interpret SSM Agent logs to understand any issues with SSM Agent and instance

### How to keep session independent.
```
Option A: keep the login in a shared database (DynamoDB). Every instance reads the login from the same table, so any instance can serve you.

Works well, but adds a database, extra software on each instance, and a database lookup on every page view.

Option B: keep the login in the user's browser, in an encrypted cookie. This is my recommendation. After login, the server gives the browser a sealed, tamper-proof cookie that holds the login data: name, login time, and page count. The browser sends it back with every request. Every instance has the same key, so any of them can open the cookie and read it. Nothing is stored on any server.

Instances can be patched, replaced, or scaled freely without logging anyone out.
No database to pay for or manage.
It's built into ASP.NET, so no extra software is needed.
This is how most modern web apps handle logins.
```
