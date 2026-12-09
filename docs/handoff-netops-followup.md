<!--
Maintainer note. The Markdown preview hides this comment, so copying from the preview
leaves it out of the email. Copy from the preview, not the raw text, so the lists paste
into Outlook as formatting. Attach docs/handoff-netops.md, whose status section has the
full evidence. Drafted December 9, 2026; before sending, check the dates and results
against that status section and the network check's latest run (task 12).
-->

**To:** DOT Netops
**Subject:** N3 follow-up: no internet replies for 10.231.230.0/23 (claude-gateway attachment)

Hi,

Thanks for the routing work on our Transit Gateway attachment, `tgw-attach-0f0dfd97dca1a604f` in account `577881328002`. Most of request N3 now works. One item is left, and it keeps the gateway from starting in either environment.

**What works**

- The attachment is associated with `tgw-rtb-034b936460031dc3e` (item 1).
- The state network reaches our load balancers in both load balancer subnets, `10.231.230.128/26` and `10.231.231.128/26`, and gets their replies (items 2 and 4).
- Our tasks reach your private addresses `10.231.196.89`, `10.231.196.124`, and `10.231.197.109` on TCP 443, and those answer.

**What doesn't: internet egress (item 3)**

Our test tasks in the app subnets, for example `10.231.230.93` and `10.231.231.90`, send HTTPS to public addresses through the attachment and get no reply. Those addresses include our ECR registry at `3.16.115.162` and `3.17.19.141`. VPC flow logs on each task's own network interface show the connections going out and nothing coming back within 25 minutes. We saw the same result on December 1, 3, and 8, 2026.

Replies from your private addresses do come back, so the attachment and the routes between our VPC and yours work. The internet traffic stops somewhere past our VPC: at the Transit Gateway's default route, or in the shared services VPC on its way out or back. Without internet egress, our containers can't download their images, so the gateway can't start.

**Could you check**

1. That `tgw-rtb-034b936460031dc3e` sends `0.0.0.0/0` to the shared services VPC's attachment.
2. That the shared services VPC routes replies for `10.231.230.0/23` back to the Transit Gateway.
3. That the shared services NAT and firewall allow `10.231.230.0/23` out to the internet on TCP 443. If the firewall allows source blocks from a list, ours may need adding.

**A smaller question:** connections from the state network reach our load balancers with their source changed to `10.226.90.193`. Is that translation expected, and will it stay? Our logs will show that address in place of each developer's own, so we'd like to note it.

Once you've made a change, I can rerun our network check the same day and send you the results. I'm also glad to get on a call while you look. The original request, with a status section, is attached.

Thanks,

Matthew Rogers
ODOT, matthew.rogers@dot.ohio.gov
